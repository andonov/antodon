%% eagent_triples.erl — knowledge triples, the STEM Agent paper's semantic
%% memory (docs/STEM.md): facts as (subject, predicate, object) per
%% knowledge domain, beside the documents' passages.
%%
%% Where they come from (each with its source):
%%   documents    extract/3: the model reads each passage of a document added
%%                to the domain and states its facts as triples; in the
%%                background, one extraction at a time. An instance asks
%%                for it with "knowledge_graph": true in its profile
%%                (vector_knowledge_store calls extract/3 on ingest).
%%   corrections  a person's correct answer, the same way
%%   by hand      add/5 (POST /api/v1/knowledge/:domain/triples)
%% How they are used: facts/3, the triples about the entities a question
%% names (by their words, tags however written: vecstore_text), which a
%% document search returns beside its passages (agent_tools).
%%
%% A triple is stored once per domain (the same subject, predicate and
%% object, compared without case); removing a document's source removes the
%% triples taken from it. Kept like eagent's other tables (ets_snapshot).
-module(eagent_triples).
-behaviour(gen_server).

-export([start_link/0, add/5, facts/3, list/2, delete/2, delete_source/2, delete_domain/1,
         extract/3, pending/0, enabled_for/1]).
-export([parse/1]).   %% pure, for tests
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(TAB, eagent_triples).
-define(MAX_PER_PASSAGE, 15).
-define(MAX_LEN, 160).
-define(SAVE_MS, 30_000).

-define(SYSTEM, <<"You extract facts from technical documentation as triples. Reply with JSON only: "
                  "{\"triples\": [[subject, predicate, object], ...]}. Each fact must be stated in the text; "
                  "subjects and objects are concrete things (devices, parts, tags such as PT-101, values with "
                  "their units, people, procedures); predicates are short verbs or relations (has part, is "
                  "replaced every, opens at, is located in). At most 15 triples; none if the text states no fact.">>).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% -- the facts -------------------------------------------------------------------

-spec add(binary(), binary(), binary(), binary(), map()) -> {ok, binary()} | {error, term()}.
add(Domain, S, P, O, Meta) ->
    case [clean(X) || X <- [S, P, O]] of
        [Sc, Pc, Oc] when Sc =/= <<>>, Pc =/= <<>>, Oc =/= <<>> ->
            gen_server:call(?MODULE, {add, Domain, Sc, Pc, Oc, Meta});
        _ -> {error, <<"subject, predicate and object: non-empty text, at most 160 characters">>}
    end.

%% The triples about the entities Question names, best first: [map()].
-spec facts(binary(), binary(), pos_integer()) -> [map()].
facts(Domain, Question, Limit) ->
    Words = lists:usort(vecstore_text:terms(Question)) -- stop(),
    case Words of
        [] -> [];
        _ ->
            Matching = [{Score, T} || T <- in_domain(Domain), Score <- [score(T, Words)], Score > 0],
            [view(T) || {_, T} <- lists:sublist(lists:reverse(lists:keysort(1, Matching)), Limit)]
    end.

%% Every triple of Domain, or those naming Entity.
-spec list(binary(), binary() | undefined) -> [map()].
list(Domain, undefined) -> [view(T) || T <- in_domain(Domain)];
list(Domain, Entity) -> facts(Domain, Entity, 1000).

-spec delete(binary(), binary()) -> ok.
delete(Domain, Id) -> gen_server:call(?MODULE, {delete, Domain, Id}).

-spec delete_source(binary(), binary()) -> {ok, non_neg_integer()}.
delete_source(Domain, Source) -> gen_server:call(?MODULE, {delete_source, Domain, Source}).

-spec delete_domain(binary()) -> ok.
delete_domain(Domain) -> gen_server:call(?MODULE, {delete_domain, Domain}).

%% -- extraction --------------------------------------------------------------------

%% Queue Text (a document, or a person's correct answer) for extraction.
-spec extract(binary(), binary(), binary()) -> ok.
extract(Domain, Source, Text) when is_binary(Text), Text =/= <<>> ->
    gen_server:cast(?MODULE, {extract, Domain, Source, Text});
extract(_, _, _) -> ok.

%% Extractions waiting or running.
-spec pending() -> non_neg_integer().
pending() -> gen_server:call(?MODULE, pending).

%% Does an instance keep triples for Domain? Its profile says
%% "knowledge_graph": true (the instance named Domain, or one whose
%% docs_domain it is).
-spec enabled_for(binary()) -> boolean().
enabled_for(Domain) ->
    Flag = fun(P) -> maps:get(<<"knowledge_graph">>, P, false) =:= true end,
    case catch device_profiles:get_profile(Domain) of
        {ok, P} -> Flag(P);
        _ ->
            lists:any(fun(#{<<"id">> := Id}) ->
                          case catch device_profiles:get_profile(Id) of
                              {ok, #{<<"docs_domain">> := D} = P} when D =:= Domain -> Flag(P);
                              _ -> false
                          end
                      end, catch_list(fun device_profiles:list_profiles/0))
    end.

%% The model's reply: the valid triples in it (at most 15).
-spec parse(binary()) -> [{binary(), binary(), binary()}].
parse(Reply) ->
    case catch learn_llm:parse_json(Reply) of
        #{<<"triples">> := L} when is_list(L) ->
            lists:sublist([{S, P, O} || [S0, P0, O0] <- L, is_binary(S0), is_binary(P0), is_binary(O0),
                                        S <- [clean(S0)], P <- [clean(P0)], O <- [clean(O0)],
                                        S =/= <<>>, P =/= <<>>, O =/= <<>>], ?MAX_PER_PASSAGE);
        _ -> []
    end.

%% -- the process ---------------------------------------------------------------------

init([]) ->
    Dir = ets_snapshot:usable_dir(eagent_stats:dir()),
    _ = ets_snapshot:restore(?TAB, Dir, fun() -> ets:new(?TAB, [named_table, protected, set, {read_concurrency, true}]) end),
    erlang:send_after(?SAVE_MS, self(), save),
    {ok, #{dir => Dir, dirty => false, queue => queue:new(), worker => undefined}}.

handle_call({add, Domain, S, P, O, Meta}, _From, St) ->
    {reply, {ok, insert(Domain, S, P, O, Meta)}, St#{dirty => true}};
handle_call({delete, Domain, Id}, _From, St) ->
    case ets:lookup(?TAB, Id) of
        [{_, #{domain := Domain}}] -> ets:delete(?TAB, Id);
        _ -> ok
    end,
    {reply, ok, St#{dirty => true}};
handle_call({delete_source, Domain, Source}, _From, St) ->
    Ids = [Id || {Id, #{domain := D, source := S}} <- ets:tab2list(?TAB), D =:= Domain, S =:= Source],
    [ets:delete(?TAB, Id) || Id <- Ids],
    {reply, {ok, length(Ids)}, St#{dirty => true}};
handle_call({delete_domain, Domain}, _From, St) ->
    [ets:delete(?TAB, Id) || {Id, #{domain := D}} <- ets:tab2list(?TAB), D =:= Domain],
    {reply, ok, St#{dirty => true}};
handle_call(pending, _From, #{queue := Q, worker := W} = St) ->
    {reply, queue:len(Q) + case W of undefined -> 0; _ -> 1 end, St};
handle_call(_, _From, St) -> {reply, {error, unknown}, St}.

handle_cast({extract, Domain, Source, Text}, #{queue := Q} = St) ->
    {noreply, next(St#{queue => queue:in({Domain, Source, Text}, Q)})};
handle_cast({extracted, Domain, Source, Triples}, St) ->
    [insert(Domain, S, P, O, #{source => Source, from => from(Source)}) || {S, P, O} <- Triples],
    {noreply, St#{dirty => true}};
handle_cast(_, St) -> {noreply, St}.

handle_info({'DOWN', Ref, process, _, _}, #{worker := Ref} = St) ->
    {noreply, next(St#{worker => undefined})};
handle_info(save, St) ->
    erlang:send_after(?SAVE_MS, self(), save),
    {noreply, save(St)};
handle_info(_, St) -> {noreply, St}.

terminate(_, St) -> _ = save(St), ok.

%% One extraction at a time: the model is shared with every instance.
next(#{worker := undefined, queue := Q} = St) ->
    case queue:out(Q) of
        {{value, {Domain, Source, Text}}, Q1} ->
            Self = self(),
            {_, Ref} = spawn_monitor(fun() -> gen_server:cast(Self, {extracted, Domain, Source, run(Text)}) end),
            St#{queue => Q1, worker => Ref};
        {empty, _} -> St
    end;
next(St) -> St.

%% The model over each passage of Text (kb_chunker), its triples together.
run(Text) ->
    Passages = [T || #{text := T} <- catch_list(fun() -> kb_chunker:chunk(Text, markdown, #{}) end)],
    lists:append([ask(P) || P <- lists:sublist(Passages, 50)]).

ask(Passage) ->
    case catch learn_llm:chat(learn_llm_cfg:model(), ?SYSTEM, Passage, #{temperature => 0.0}) of
        {ok, Reply} -> parse(Reply);
        Other -> logger:notice("[triples] extraction failed: ~0p", [Other]), []
    end.

insert(Domain, S, P, O, Meta) ->
    Id = id(Domain, S, P, O),
    case ets:lookup(?TAB, Id) of
        [{_, _}] -> ok;
        [] -> ets:insert(?TAB, {Id, #{id => Id, domain => Domain, subject => S, predicate => P, object => O,
                                      source => maps:get(source, Meta, <<"manual">>),
                                      from => maps:get(from, Meta, manual),
                                      at => erlang:system_time(millisecond)}})
    end,
    Id.

save(#{dirty := false} = St) -> St;
save(#{dir := Dir} = St) -> _ = ets_snapshot:save([?TAB], Dir), St#{dirty => false}.

%% -- helpers ----------------------------------------------------------------------------

in_domain(Domain) ->
    case catch ets:tab2list(?TAB) of
        L when is_list(L) -> [T || {_, #{domain := D} = T} <- L, D =:= Domain];
        _ -> []
    end.

%% How well a triple matches a question's words: words it shares in its subject
%% and object count most, in its predicate less.
score(#{subject := S, predicate := P, object := O}, Words) ->
    In = fun(X) -> length([W || W <- lists:usort(vecstore_text:terms(X)), lists:member(W, Words)]) end,
    2 * In(S) + 2 * In(O) + In(P).

view(T) -> maps:with([id, subject, predicate, object, source, from], T).

from(<<"correction:", _/binary>>) -> correction;
from(_) -> document.

id(Domain, S, P, O) ->
    Key = term_to_binary({Domain, string:lowercase(S), string:lowercase(P), string:lowercase(O)}),
    binary:encode_hex(binary:part(crypto:hash(sha256, Key), 0, 8), lowercase).

clean(X) when is_binary(X) ->
    T = string:trim(re:replace(X, "\\s+", " ", [global, unicode, {return, binary}])),
    case string:length(T) > ?MAX_LEN of true -> <<>>; false -> T end;
clean(_) -> <<>>.

stop() -> [<<"the">>, <<"a">>, <<"an">>, <<"is">>, <<"are">>, <<"of">>, <<"what">>, <<"which">>, <<"how">>, <<"does">>,
           <<"do">>, <<"in">>, <<"on">>, <<"for">>, <<"to">>, <<"and">>, <<"or">>, <<"it">>, <<"its">>, <<"this">>,
           <<"that">>, <<"with">>, <<"my">>, <<"your">>, <<"me">>, <<"tell">>, <<"now">>, <<"there">>, <<"be">>].

catch_list(F) -> try F() of L when is_list(L) -> L; _ -> [] catch _:_ -> [] end.
