%% vector_knowledge_store.erl
%%
%% Bridges the agents.erl knowledge retrieval API to vecstore, eagent's vector store.
%%
%% Each "domain" in the agents knowledge system maps to a named
%% vecstore store (vkb_<domain>). Text is embedded by
%% kb_embeddings, which only talks to a local OpenAI-compatible endpoint.
%% Embedding happens in the caller's process, so a slow embeddings server
%% never blocks other callers of this gen_server.
%%
%% Public API:
%%
%%   start_link()
%%   index_document(Domain, DocId, Text)          → embeds + inserts one chunk
%%   index_document(Domain, DocId, Text, Meta)
%%   ingest(Domain, Source, Text, Opts)           → chunks a whole document,
%%                                                  replacing its earlier chunks
%%   search(Domain, QueryText, K)                 → [{Score, DocId, Meta}]
%%   delete_document(Domain, DocId)
%%   delete_source(Domain, Source)
%%   list_domains() / domain_exists(Domain)
%%   store_stats(Domain)
%%
-module(vector_knowledge_store).
-behaviour(gen_server).

-export([
    start_link/0,
    index_document/3, index_document/4,
    ingest/4,
    search/3, search/4,
    delete_document/2,
    delete_source/2,
    list_domains/0,
    domain_exists/1,
    valid_domain_name/1,
    store_stats/1,
    delete_domain/1,
    source_texts/1,
    sources/1,
    ensure_store/1
]).

-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-define(SERVER, ?MODULE).

-record(state, {
    stores = #{} :: #{atom() => atom()}   %% domain → store name
}).

%%=============================================================================
%% Public API
%%=============================================================================

start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

%% Embed text and insert it into the named domain store as one entry.
-spec index_document(atom() | binary(), binary(), binary()) -> ok | {error, term()}.
index_document(Domain, DocId, Text) ->
    index_document(Domain, DocId, Text, #{}).

-spec index_document(atom() | binary(), binary(), binary(), map()) -> ok | {error, term()}.
index_document(Domain, DocId, Text, Meta) ->
    case kb_embeddings:embed([Text]) of
        {ok, [Vector]} ->
            vecstore:insert(store(Domain), DocId, Vector, Meta#{<<"text">> => Text});
        {error, _} = Err ->
            Err
    end.

%% Chunk a whole document (kb_chunker), embed all chunks, then replace any
%% chunks previously ingested from the same Source. Nothing is removed if
%% chunking or embedding fails.
%%
%% Opts: format (markdown | text, default from Source's extension),
%%       chunk_size, overlap, metadata (map added to every chunk).
-spec ingest(atom() | binary(), binary(), binary(), map()) ->
    {ok, #{chunks := non_neg_integer(), replaced := non_neg_integer()}} | {error, term()}.
ingest(Domain, Source, Text, Opts) ->
    Format = maps:get(format, Opts, kb_chunker:format_for(Source)),
    Chunks = kb_chunker:chunk(Text, Format, Opts),
    case kb_embeddings:embed([T || #{text := T} <- Chunks]) of
        {ok, Vectors} ->
            Store = store(Domain),
            {ok, Replaced} = delete_source_entries(Store, Source),
            Extra = maps:get(metadata, Opts, #{}),
            Results = [vecstore:insert(Store, chunk_id(Source, I), V,
                           Extra#{<<"text">> => T, <<"source">> => Source,
                                  <<"heading">> => H, <<"chunk">> => I})
                       || {#{text := T, heading := H, index := I}, V} <- lists:zip(Chunks, Vectors)],
            case [R || R <- Results, R =/= ok] of
                []        -> catch vecstore:sync(Store),
                             %% its facts as triples too, where the instance keeps them
                             triples_for(Domain, Source, Text),
                             {ok, #{chunks => length(Chunks), replaced => Replaced}};
                [Err | _] -> {error, {insert_failed, Err}}
            end;
        {error, _} = Err ->
            Err
    end.

%% The K best chunks for QueryText: by meaning and by its words together
%% (vecstore ranks both: a tag such as "pt_101" is found where the text
%% says "PT-101", which embeddings alone miss). Score = cosine similarity.
%% Without an embeddings endpoint, by its words alone (score = BM25 / (1 + BM25),
%% metadata match => keywords). Opts: hybrid => false for meaning alone (the
%% procedures' similarity threshold is a cosine).
-spec search(atom() | binary(), binary(), pos_integer()) ->
    {ok, [{float(), binary(), map()}]} | {error, term()}.
search(Domain, QueryText, K) ->
    search(Domain, QueryText, K, #{}).

-spec search(atom() | binary(), binary(), pos_integer(), map()) ->
    {ok, [{float(), binary(), map()}]} | {error, term()}.
search(Domain, QueryText, K, Opts) ->
    Hybrid = maps:get(hybrid, Opts, true),
    %% filter => fun((Id, Meta) -> boolean()): only what it admits is ranked (vecstore)
    FOpts = maps:with([filter], Opts),
    case kb_embeddings:embed([QueryText]) of
        {ok, [QueryVector]} ->
            SOpts = case Hybrid of true -> FOpts#{text => QueryText}; false -> FOpts end,
            case vecstore:search(store(Domain), QueryVector, K, SOpts) of
                {ok, Results} -> {ok, format_results(Results)};
                Err -> Err
            end;
        {error, _} = Err when Hybrid ->
            case catch vecstore:search_text(store(Domain), QueryText, K, FOpts) of
                {ok, Hits} -> {ok, [{S / (1 + S), Id, M#{<<"match">> => <<"keywords">>}} || {Id, M, S} <- Hits]};
                _ -> Err
            end;
        {error, _} = Err ->
            Err
    end.

-spec delete_document(atom() | binary(), binary()) -> ok | {error, term()}.
delete_document(Domain, DocId) ->
    vecstore:delete(store(Domain), DocId).

%% Remove every chunk ingested from Source; returns how many were removed.
-spec delete_source(atom() | binary(), binary()) -> {ok, non_neg_integer()}.
delete_source(Domain, Source) ->
    _ = catch eagent_triples:delete_source(to_bin(Domain), Source),
    delete_source_entries(store(Domain), Source).

%% A document added to a domain whose instance keeps triples (eagent_triples):
%% the earlier ones from this source go, the new text is extracted.
triples_for(Domain, Source, Text) ->
    D = to_bin(Domain),
    case catch eagent_triples:enabled_for(D) of
        true ->
            _ = catch eagent_triples:delete_source(D, Source),
            catch eagent_triples:extract(D, Source, Text);
        _ -> ok
    end.

to_bin(D) when is_atom(D) -> atom_to_binary(D, utf8);
to_bin(D) -> D.

%% Domains opened since startup plus those kept on disk by vecstore
%% (vkb_<domain>.vst), so indexed domains are listed after a restart too.
-spec list_domains() -> [atom()].
list_domains() ->
    gen_server:call(?SERVER, list_domains).

%% True if Domain was indexed before. Never creates a store or a new atom, so
%% it is safe for untrusted names (e.g. a domain chosen by an LLM).
-spec domain_exists(binary() | atom()) -> boolean().
domain_exists(Domain) when is_atom(Domain) ->
    lists:member(Domain, list_domains());
domain_exists(Domain) when is_binary(Domain) ->
    lists:member(Domain, [atom_to_binary(D, utf8) || D <- list_domains()]).

%% Names allowed when creating a domain: lowercase letters, digits, _ and -,
%% at most 64 characters. Keeps store names and DETS file names tame.
-spec valid_domain_name(binary()) -> boolean().
valid_domain_name(Name) when is_binary(Name) ->
    re:run(Name, <<"^[a-z0-9][a-z0-9_-]{0,63}$">>) =/= nomatch;
valid_domain_name(_) ->
    false.

%% Forget a whole domain: its store stops and its files are removed (the
%% snapshot, and any earlier format's, converted or not).
-spec delete_domain(atom() | binary()) -> ok.
delete_domain(Domain) ->
    gen_server:call(?SERVER, {delete_domain, Domain}, 30000).

-spec store_stats(atom() | binary()) -> {ok, map()} | {error, term()}.
store_stats(Domain) ->
    vecstore:get_stats(store(Domain)).

%% Ensure a domain store exists (idempotent).
-spec ensure_store(atom() | binary()) -> ok.
ensure_store(Domain) ->
    _ = store(Domain),
    ok.

%%=============================================================================
%% gen_server callbacks
%%=============================================================================

init([]) ->
    %% Ensure the vector store's application is running.
    case application:ensure_all_started(vecstore) of
        {ok, _} -> ok;
        {error, {already_started, _}} -> ok;
        {error, Reason} ->
            logger:warning("vector_knowledge_store: vecstore start failed: ~p", [Reason])
    end,
    {ok, #state{}}.

handle_call({store, Domain}, _From, State) ->
    {StoreName, NewState} = get_or_create_store(Domain, State),
    {reply, StoreName, NewState};

handle_call({delete_domain, Domain0}, _From, #state{stores = Stores} = State) ->
    Domain = case Domain0 of B when is_binary(B) -> binary_to_atom(B, utf8); A -> A end,
    _ = catch eagent_triples:delete_domain(atom_to_binary(Domain, utf8)),
    Name = domain_to_store_name(Domain),
    _ = vecstore:stop_store(Name),
    Base = filename:join(vecstore:dir(), atom_to_list(Name)),
    [file:delete(Base ++ Ext) || Ext <- [".vst", ".evs", ".dets", ".evs.migrated", ".dets.migrated"]],
    {reply, ok, State#state{stores = maps:remove(Domain, Stores)}};
handle_call(list_domains, _From, #state{stores = Stores} = State) ->
    {reply, lists:usort(maps:keys(Stores) ++ persisted_domains()), State};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) -> {noreply, State}.
handle_info(_Info, State) -> {noreply, State}.
terminate(_Reason, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.

%%=============================================================================
%% Internal helpers
%%=============================================================================

%% The store name for a domain, starting the store if needed.
store(Domain) ->
    gen_server:call(?SERVER, {store, Domain}).

%% Return the atom store name for a domain, creating the store if needed.
get_or_create_store(Domain, State) when is_binary(Domain) ->
    get_or_create_store(binary_to_atom(Domain, utf8), State);
get_or_create_store(Domain, #state{stores = Stores} = State) when is_atom(Domain) ->
    StoreName = domain_to_store_name(Domain),
    case maps:is_key(Domain, Stores) of
        true ->
            {StoreName, State};
        false ->
            case vecstore:create_store(StoreName) of
                {ok, _Pid} -> ok;
                {error, {already_started, _}} -> ok;
                {error, Reason} ->
                    logger:warning("vector_knowledge_store: create_store ~p failed: ~p",
                                   [StoreName, Reason])
            end,
            {StoreName, State#state{stores = Stores#{Domain => StoreName}}}
    end.

domain_to_store_name(Domain) ->
    list_to_atom("vkb_" ++ atom_to_list(Domain)).

persisted_domains() ->
    %% "vkb_" is 4 characters; a store is kept as <name>.vst (vecstore's
    %% snapshot), or in an earlier format (.evs, .dets) until its first start
    %% converts it
    lists:usort([list_to_atom(string:slice(F, 4, length(F) - 4 - length(Ext)))
                 || Ext <- [".vst", ".evs", ".dets"],
                    F <- filelib:wildcard("vkb_*" ++ Ext, vecstore:dir()),
                    length(F) > 4 + length(Ext)]).

%% Each document's text again, from its chunks in order: [{Source, Text}].
-spec source_texts(atom() | binary()) -> [{binary(), binary()}].
source_texts(Domain) ->
    case catch vecstore:get_all_vectors(store(Domain)) of
        {ok, All} ->
            By = lists:foldl(fun(#{metadata := #{<<"source">> := S, <<"text">> := T} = M}, A) ->
                                     maps:update_with(S, fun(L) -> [{maps:get(<<"chunk">>, M, 0), T} | L] end,
                                                      [{maps:get(<<"chunk">>, M, 0), T}], A);
                                (_, A) -> A
                             end, #{}, maps:values(All)),
            [{S, iolist_to_binary(lists:join(<<"\n\n">>, [T || {_, T} <- lists:keysort(1, Cs)]))}
             || {S, Cs} <- lists:sort(maps:to_list(By))];
        _ -> []
    end.

%% The domain's documents: [#{source, chunks}], by source.
-spec sources(atom() | binary()) -> {ok, [map()]} | {error, term()}.
sources(Domain) ->
    case catch vecstore:get_all_vectors(store(Domain)) of
        {ok, All} ->
            Counts = lists:foldl(fun(#{metadata := M}, A) ->
                                     S = maps:get(<<"source">>, M, <<"(one entry)">>),
                                     maps:update_with(S, fun(C) -> C + 1 end, 1, A)
                                 end, #{}, maps:values(All)),
            {ok, [#{<<"source">> => S, <<"chunks">> => C} || {S, C} <- lists:sort(maps:to_list(Counts))]};
        {error, _} = E -> E;
        Other -> {error, Other}
    end.

delete_source_entries(Store, Source) ->
    {ok, All} = vecstore:get_all_vectors(Store),
    Ids = [Id || {Id, #{metadata := #{<<"source">> := S}}} <- maps:to_list(All), S =:= Source],
    [ok = vecstore:delete(Store, Id) || Id <- Ids],
    {ok, length(Ids)}.

chunk_id(Source, I) ->
    <<Source/binary, "#", (integer_to_binary(I))/binary>>.

%% vecstore:search returns [{Id, Metadata, Distance}]
%% We normalise to [{Score, Id, Meta}] where Score = 1 - Distance
%% (cosine distance 0 = identical → score 1.0)
format_results(Results) ->
    lists:map(fun({Id, Meta, Distance}) ->
        Score = 1.0 - Distance,
        {Score, Id, Meta}
    end, Results).
