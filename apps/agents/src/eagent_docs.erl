%% eagent_docs.erl — documents kept as they were written, with their versions,
%% beside the knowledge store's chunks: created, read, searched and edited by
%% people (documents_handler) and by instances (eagent_owner_tools).
%%
%% The knowledge store (vector_knowledge_store) keeps a document only as
%% overlapping chunks; a text cannot be read back from them as it was, so
%% neither edited. Here each document is kept whole, in its domain:
%%
%%   <dir>/<domain>/<id>/doc.json   title, format, tags, metadata, version,
%%                                  who and when, the versions' notes
%%                      v<N>.txt    the text of version N
%%
%% <dir> is AGENTS_DOCS_DIR, else $AGENTS_DATA_DIR/documents. Every save
%% writes a new version (the last ?MAX_VERSIONS are kept) and replaces the
%% document's chunks in the knowledge store (source = its id), so
%% knowledge_base_retrieval finds the new text. The chunks are made after the
%% save, in the caller, and again if a newer version was saved meanwhile; a
%% document is kept even when there is no embeddings endpoint (index.status
%% says so) and is then found by search/3's words.
%%
%% An edit may carry base_version, the version it was made on: if the
%% document has changed since, it is refused (conflict) instead of
%% overwriting someone's change. Writes go through this server, one at a
%% time; reads read the files.
-module(eagent_docs).
-behaviour(gen_server).

-export([start_link/0, start_link/1, dir/0,
         create/3, get/2, get/3, list/2, search/3, update/4, delete/3,
         versions/2, restore/4, import/5, apply_approved/1, valid_id/1, reindex/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-compile({no_auto_import, [get/2]}).

-define(TAB, eagent_docs).
-define(MAX_VERSIONS, 50).
-define(MAX_TEXT, 20 * 1024 * 1024).
-define(SNIPPET, 240).

%% -- API ------------------------------------------------------------------------

start_link() -> start_link(#{}).

%% Opts: dir (default dir/0), index (false: no knowledge store, for tests).
start_link(Opts) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

-spec dir() -> string().
dir() ->
    case os:getenv("AGENTS_DOCS_DIR") of
        D when is_list(D), D =/= "" -> D;
        _ -> filename:join(os:getenv("AGENTS_DATA_DIR", "data"), "documents")
    end.

%% A new document. Doc: title (needed), text, id (else made from the title),
%% format (markdown | text; default markdown), tags, metadata.
-spec create(binary(), map(), binary()) -> {ok, map()} | {error, term()}.
create(Domain, Doc, By) ->
    with_index(gen_server:call(?MODULE, {create, Domain, Doc, By}, 60_000)).

%% The current version, with its text.
-spec get(binary(), binary()) -> {ok, map()} | {error, not_found}.
get(Domain, Id) ->
    case ets:lookup(?TAB, {Domain, Id}) of
        [{_, Meta}] -> with_text(Domain, Id, Meta, maps:get(<<"version">>, Meta));
        [] -> {error, not_found}
    end.

%% An earlier version, with its text.
-spec get(binary(), binary(), pos_integer()) -> {ok, map()} | {error, not_found | no_such_version}.
get(Domain, Id, Version) ->
    case ets:lookup(?TAB, {Domain, Id}) of
        [{_, Meta}] -> with_text(Domain, Id, Meta, Version);
        [] -> {error, not_found}
    end.

%% A domain's documents (no text), newest change first. Filter: tag, title
%% (a part of it, any case).
-spec list(binary(), map()) -> [map()].
list(Domain, Filter) ->
    Tag = maps:get(tag, Filter, undefined),
    Title = case maps:get(title, Filter, undefined) of T when is_binary(T), T =/= <<>> -> string:lowercase(T); _ -> undefined end,
    L = [M || {{D, _}, M} <- ets:tab2list(?TAB), D =:= Domain,
              Tag =:= undefined orelse lists:member(Tag, maps:get(<<"tags">>, M, [])),
              Title =:= undefined orelse string:find(string:lowercase(maps:get(<<"title">>, M)), Title) =/= nomatch],
    lists:sort(fun(A, B) -> maps:get(<<"updated_at">>, A) >= maps:get(<<"updated_at">>, B) end, L).

%% The documents that best answer Query: by its words (in the title, tags and
%% text, done here, always) and by meaning (the knowledge store's chunks,
%% when there is an embeddings endpoint), one result per document:
%% [#{id, title, score, match (words | meaning | both), snippet, section}].
%% Opts: k (default 5), tag.
-spec search(binary(), binary(), map()) -> [map()].
search(Domain, Query, Opts) ->
    K = maps:get(k, Opts, 5),
    Docs = list(Domain, maps:with([tag], Opts)),
    Terms = terms(Query),
    Words = maps:from_list([{maps:get(<<"id">>, M), R} || M <- Docs, {ok, R} <- [word_hit(Domain, M, Terms)]]),
    Meaning = meaning_hits(Domain, Query, K, maps:from_list([{maps:get(<<"id">>, M), M} || M <- Docs])),
    Merged = maps:fold(fun(Id, #{score := S} = Hit, Acc) ->
                           case maps:find(Id, Acc) of
                               {ok, #{score := S0} = W} ->
                                   Acc#{Id => W#{score => max(S0, S) + 0.1 * min(S0, S), match => <<"both">>,
                                                 section => case maps:get(section, W, null) of
                                                                null -> maps:get(section, Hit, null);
                                                                Sec -> Sec
                                                            end}};
                               error -> Acc#{Id => Hit}
                           end
                       end, Words, Meaning),
    Ranked = lists:sublist(lists:sort(fun(A, B) -> maps:get(score, A) >= maps:get(score, B) end, maps:values(Merged)), K),
    [#{<<"id">> => Id, <<"title">> => T, <<"score">> => round4(S), <<"match">> => Mt,
       <<"snippet">> => Sn, <<"section">> => Sec, <<"version">> => V, <<"tags">> => Tags}
     || #{id := Id, title := T, score := S, match := Mt, snippet := Sn, version := V, tags := Tags} = R <- Ranked,
        Sec <- [maps:get(section, R, null)]].

%% Edit a document. Change: an edit (eagent_doc_edit: op and its fields),
%% and/or title, tags, metadata. Opts: base_version, by, note.
-spec update(binary(), binary(), map(), map()) -> {ok, map()} | {error, term()}.
update(Domain, Id, Change, Opts) ->
    with_index(gen_server:call(?MODULE, {update, Domain, Id, Change, Opts}, 60_000)).

-spec delete(binary(), binary(), binary()) -> ok | {error, not_found}.
delete(Domain, Id, By) ->
    gen_server:call(?MODULE, {delete, Domain, Id, By}, 60_000).

%% The versions, newest first: [#{version, at, by, note, size}].
-spec versions(binary(), binary()) -> {ok, [map()]} | {error, not_found}.
versions(Domain, Id) ->
    case ets:lookup(?TAB, {Domain, Id}) of
        [{_, M}] -> {ok, lists:reverse(maps:get(<<"versions">>, M, []))};
        [] -> {error, not_found}
    end.

%% An earlier version's text saved again as the newest version.
-spec restore(binary(), binary(), pos_integer(), binary()) -> {ok, map()} | {error, term()}.
restore(Domain, Id, Version, By) ->
    case get(Domain, Id, Version) of
        {ok, #{<<"text">> := T}} ->
            update(Domain, Id, #{op => <<"replace">>, text => T},
                   #{by => By, note => iolist_to_binary(["restored version ", integer_to_binary(Version)])});
        Err -> Err
    end.

%% An uploaded file (Markdown, text, Word, PDF) as a document: a new one, or
%% a new version of the one with this id. Name: the file's name; Doc: as for
%% create/3 (title defaults to the file's name).
-spec import(binary(), binary(), binary() | undefined, binary(), map()) -> {ok, map()} | {error, term()}.
import(Domain, Name, ContentType, Bin, Doc) ->
    Kind = eagent_doc_extract:kind(ContentType, Name),
    case eagent_doc_extract:extract(Kind, Bin) of
        {ok, Text, Format} ->
            Base = filename:rootname(filename:basename(Name)),
            Id = case maps:get(id, Doc, undefined) of
                I when is_binary(I), I =/= <<>> -> I;
                _ -> slug(Base, Format)
            end,
            By = maps:get(by, Doc, <<"upload">>),
            Fields = maps:with([tags, metadata], Doc),
            Meta = maps:merge(#{<<"imported_from">> => Name, <<"imported_as">> => atom_to_binary(Kind)},
                              maps:get(metadata, Doc, #{})),
            case ets:member(?TAB, {Domain, Id}) of
                true ->
                    update(Domain, Id, Fields#{op => <<"replace">>, text => Text, metadata => Meta},
                           #{by => By, note => <<"imported again from ", Name/binary>>});
                false ->
                    create(Domain, Fields#{id => Id, title => maps:get(title, Doc, Base), text => Text,
                                           format => Format, metadata => Meta}, By)
            end;
        {error, _} = E -> E
    end.

%% An agent's edit, approved by its owner (eagent_approvals): made now, unless
%% the document changed since it was proposed.
-spec apply_approved(map()) -> {ok, map()} | {error, term()}.
apply_approved(#{<<"domain">> := D, <<"id">> := Id, <<"edit">> := Edit} = A) ->
    update(D, Id, atomize_edit(Edit), #{base_version => maps:get(<<"base_version">>, A, undefined),
                                         by => maps:get(<<"by">>, A, <<"agent">>),
                                         note => maps:get(<<"note">>, A, null)}).

%% Ids: a file-like name, also kept as the document's knowledge store source.
-spec valid_id(term()) -> boolean().
valid_id(Id) when is_binary(Id) ->
    re:run(Id, <<"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$">>) =/= nomatch andalso binary:match(Id, <<"..">>) =:= nomatch;
valid_id(_) -> false.

%% The document's chunks in the knowledge store made again from its current text.
-spec reindex(binary(), binary()) -> map().
reindex(Domain, Id) ->
    index(Domain, Id, 3).

%% -- gen_server -------------------------------------------------------------------

init(Opts) ->
    Dir = maps:get(dir, Opts, dir()),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    catch ets:delete(?TAB),
    ets:new(?TAB, [named_table, set, protected, {read_concurrency, true}]),
    persistent_term:put({?MODULE, dir}, Dir),
    persistent_term:put({?MODULE, index}, maps:get(index, Opts, true)),
    N = load(Dir),
    logger:notice("[eagent_docs] ~b documents in ~s", [N, Dir]),
    {ok, #{dir => Dir}}.

handle_call({create, Domain, Doc, By}, _From, S) ->
    {reply, catch_invalid(fun() -> do_create(Domain, Doc, By, S) end), S};
handle_call({update, Domain, Id, Change, Opts}, _From, S) ->
    {reply, catch_invalid(fun() -> do_update(Domain, Id, Change, Opts, S) end), S};
handle_call({delete, Domain, Id, By}, _From, #{dir := Dir} = S) ->
    case ets:lookup(?TAB, {Domain, Id}) of
        [{_, M}] ->
            ok = file:del_dir_r(doc_dir(Dir, Domain, Id)),
            ets:delete(?TAB, {Domain, Id}),
            _ = index_enabled() andalso (catch vector_knowledge_store:delete_source(Domain, Id)),
            emit(<<"document.deleted">>, Domain, #{id => Id, title => maps:get(<<"title">>, M), by => By}),
            {reply, ok, S};
        [] -> {reply, {error, not_found}, S}
    end;
handle_call({set_index, Domain, Id, V, Status}, _From, S) ->
    {reply, set_index(Domain, Id, V, Status), S};
handle_call(_, _, S) -> {reply, {error, unknown_request}, S}.

handle_cast(_, S) -> {noreply, S}.
handle_info(_, S) -> {noreply, S}.
terminate(_, _) -> ok.
code_change(_, S, _) -> {ok, S}.

%% -- writes (in the server) ------------------------------------------------------

do_create(Domain, Doc, By, #{dir := Dir}) ->
    valid_domain(Domain),
    Title = need_text(title, Doc, 300),
    Text = text_field(text, Doc, <<>>),
    Format = format(maps:get(format, Doc, markdown)),
    Id = case maps:get(id, Doc, undefined) of
        undefined -> unique_id(Domain, slug(Title, Format));
        I -> valid_id(I) orelse throw({invalid, <<"id: letters, digits, . _ and -, at most 128">>}), I
    end,
    ets:member(?TAB, {Domain, Id}) andalso throw({exists, Id}),
    Now = now_ms(),
    V = #{<<"version">> => 1, <<"at">> => Now, <<"by">> => By, <<"note">> => <<"created">>, <<"size">> => byte_size(Text)},
    Meta = #{<<"id">> => Id, <<"domain">> => Domain, <<"title">> => Title, <<"format">> => atom_to_binary(Format),
             <<"tags">> => tags(maps:get(tags, Doc, [])), <<"metadata">> => metadata(maps:get(metadata, Doc, #{})),
             <<"version">> => 1, <<"created_at">> => Now, <<"created_by">> => By,
             <<"updated_at">> => Now, <<"updated_by">> => By, <<"size">> => byte_size(Text),
             <<"versions">> => [V], <<"index">> => #{<<"status">> => <<"pending">>}},
    ok = save(Dir, Domain, Id, Meta, 1, Text),
    emit(<<"document.created">>, Domain, #{id => Id, title => Title, by => By}),
    {ok, Meta}.

do_update(Domain, Id, Change, Opts, #{dir := Dir}) ->
    [{_, M}] = case ets:lookup(?TAB, {Domain, Id}) of [] -> throw(not_found); L -> L end,
    Cur = maps:get(<<"version">>, M),
    case maps:get(base_version, Opts, undefined) of
        B when is_integer(B), B =/= Cur -> throw({conflict, Cur});
        _ -> ok
    end,
    {ok, Old} = file:read_file(version_file(Dir, Domain, Id, Cur)),
    New = case maps:is_key(op, Change) of
        true ->
            case eagent_doc_edit:edit(Old, Change) of
                {ok, T} when byte_size(T) =< ?MAX_TEXT -> T;
                {ok, _} -> throw({invalid, <<"the document would be larger than 20 MB">>});
                {error, Why} -> throw({invalid, Why})
            end;
        false -> Old
    end,
    Fields = maps:merge(
        maps:from_list([{<<"title">>, need_text(title, Change, 300)} || maps:is_key(title, Change)]),
        maps:from_list([{<<"tags">>, tags(maps:get(tags, Change))} || maps:is_key(tags, Change)] ++
                       [{<<"metadata">>, maps:merge(maps:get(<<"metadata">>, M, #{}), metadata(maps:get(metadata, Change)))}
                        || maps:is_key(metadata, Change)])),
    case New =:= Old andalso maps:size(Fields) =:= 0 of
        true -> {ok, M#{<<"unchanged">> => true}};
        false ->
            By = maps:get(by, Opts, <<"unknown">>),
            Now = now_ms(),
            Note = case maps:get(note, Opts, null) of
                N when is_binary(N), N =/= <<>> -> N;
                _ when New =:= Old -> <<"title, tags or metadata">>;
                _ -> eagent_doc_edit:describe(Change)
            end,
            V = Cur + 1,
            Versions = last(?MAX_VERSIONS, maps:get(<<"versions">>, M, []) ++
                                     [#{<<"version">> => V, <<"at">> => Now, <<"by">> => By, <<"note">> => Note,
                                        <<"size">> => byte_size(New)}]),
            Meta = maps:merge(M, Fields#{<<"version">> => V, <<"updated_at">> => Now, <<"updated_by">> => By,
                                         <<"size">> => byte_size(New), <<"versions">> => Versions,
                                         <<"index">> => #{<<"status">> => <<"pending">>}}),
            ok = save(Dir, Domain, Id, Meta, V, New),
            prune(Dir, Domain, Id, V - ?MAX_VERSIONS),
            emit(<<"document.updated">>, Domain, #{id => Id, version => V, note => Note, by => By}),
            {ok, Meta}
    end.

catch_invalid(F) ->
    try F()
    catch throw:not_found -> {error, not_found};
          throw:{exists, Id} -> {error, {exists, Id}};
          throw:{conflict, V} -> {error, {conflict, V}};
          throw:{invalid, Why} -> {error, {invalid, Why}}
    end.

%% the text first, then doc.json: a document's meta never names a missing version
save(Dir, Domain, Id, Meta, V, Text) ->
    ok = filelib:ensure_dir(filename:join(doc_dir(Dir, Domain, Id), "x")),
    ok = write_atomic(version_file(Dir, Domain, Id, V), Text),
    ok = write_atomic(meta_file(Dir, Domain, Id), jsx:encode(Meta, [space, {indent, 2}])),
    ets:insert(?TAB, {{Domain, Id}, Meta}),
    ok.

set_index(Domain, Id, Version, Status) ->
    case ets:lookup(?TAB, {Domain, Id}) of
        [{_, #{<<"version">> := Version} = M}] ->
            M1 = M#{<<"index">> => Status},
            ets:insert(?TAB, {{Domain, Id}, M1}),
            _ = write_atomic(meta_file(persistent_term:get({?MODULE, dir}), Domain, Id), jsx:encode(M1, [space, {indent, 2}])),
            ok;
        _ -> ok
    end.

last(N, L) -> lists:nthtail(max(0, length(L) - N), L).

prune(_Dir, _Domain, _Id, Upto) when Upto < 1 -> ok;
prune(Dir, Domain, Id, Upto) ->
    [file:delete(F) || F <- filelib:wildcard(filename:join(doc_dir(Dir, Domain, Id), "v*.txt")),
                       N <- [version_of(F)], is_integer(N), N =< Upto],
    ok.

version_of(F) ->
    case catch binary_to_integer(re:replace(filename:basename(F), <<"^v|\\.txt$">>, <<>>, [global, {return, binary}])) of
        N when is_integer(N) -> N;
        _ -> undefined
    end.

write_atomic(File, Data) ->
    Tmp = File ++ ".tmp",
    case file:write_file(Tmp, Data) of
        ok -> file:rename(Tmp, File);
        E -> E
    end.

load(Dir) ->
    Metas = [M || F <- filelib:wildcard(filename:join([Dir, "*", "*", "doc.json"])),
                  {ok, B} <- [file:read_file(F)],
                  M <- [catch jsx:decode(B, [return_maps])], is_map(M)],
    [ets:insert(?TAB, {{D, I}, M}) || #{<<"domain">> := D, <<"id">> := I} = M <- Metas],
    length(Metas).

%% -- the knowledge store (in the caller) ---------------------------------------------

with_index({ok, #{<<"unchanged">> := true} = M}) -> {ok, maps:remove(<<"unchanged">>, M)};
with_index({ok, #{<<"domain">> := D, <<"id">> := Id} = M}) ->
    {ok, M#{<<"index">> => index(D, Id, 3)}};
with_index(Other) -> Other.

%% Chunks for the current version; again while a newer one was saved meanwhile.
index(Domain, Id, Tries) ->
    case index_enabled() of
        false -> #{<<"status">> => <<"off">>};
        true ->
            case get(Domain, Id) of
                {ok, #{<<"version">> := V, <<"text">> := T, <<"format">> := F, <<"title">> := Title}} ->
                    Status = case catch vector_knowledge_store:ingest(Domain, Id, T,
                                            #{format => binary_to_atom(F),
                                              metadata => #{<<"title">> => Title, <<"doc_version">> => V}}) of
                        {ok, #{chunks := N}} -> #{<<"status">> => <<"indexed">>, <<"chunks">> => N, <<"version">> => V};
                        {error, {embeddings_not_configured, _}} ->
                            #{<<"status">> => <<"words_only">>,
                              <<"note">> => <<"no embeddings endpoint: found by its words">>};
                        Err -> #{<<"status">> => <<"failed">>, <<"error">> => fmt(Err)}
                    end,
                    case get(Domain, Id) of
                        {ok, #{<<"version">> := V}} -> gen_server:call(?MODULE, {set_index, Domain, Id, V, Status}), Status;
                        {ok, _} when Tries > 1 -> index(Domain, Id, Tries - 1);
                        _ -> Status
                    end;
                _ -> #{<<"status">> => <<"gone">>}
            end
    end.

index_enabled() -> persistent_term:get({?MODULE, index}, true) =:= true.

%% -- search ----------------------------------------------------------------------------

terms(Q) ->
    lists:usort([T || T <- re:split(string:lowercase(Q), <<"[^\\p{L}\\p{N}_]+">>, [unicode, {return, binary}]),
                      string:length(T) >= 2]).

%% Scored like BM25 without the corpus: each term's count in the text,
%% saturated, with the title and tags counting thrice; every term found
%% scores more than many of one.
word_hit(_, _, []) -> none;
word_hit(Domain, M, Terms) ->
    case get(Domain, maps:get(<<"id">>, M)) of
        {ok, #{<<"text">> := Text}} ->
            Low = string:lowercase(Text),
            Head = string:lowercase(iolist_to_binary([maps:get(<<"title">>, M), " ",
                                                      lists:join(<<" ">>, maps:get(<<"tags">>, M, []))])),
            Counts = [{T, count(Low, T), count(Head, T)} || T <- Terms],
            Found = [X || {_, C, H} = X <- Counts, C + H > 0],
            case Found of
                [] -> none;
                _ ->
                    Raw = lists:sum([tf(C) + 3 * tf(H) || {_, C, H} <- Found]),
                    Coverage = length(Found) / length(Terms),
                    Score = Coverage * Raw / (1 + Raw),
                    First = hd([T || {T, C, _} <- Found, C > 0] ++ [none]),
                    {ok, #{id => maps:get(<<"id">>, M), title => maps:get(<<"title">>, M), score => Score,
                           match => <<"words">>, snippet => snippet(Text, Low, First),
                           section => section_at(Text, Low, First),
                           version => maps:get(<<"version">>, M), tags => maps:get(<<"tags">>, M, [])}}
            end;
        _ -> none
    end.

count(Bin, T) -> length(binary:matches(Bin, T)).
tf(0) -> 0;
tf(N) -> N / (N + 1.2) * 2.2.

meaning_hits(Domain, Query, K, Docs) ->
    case index_enabled() andalso vector_knowledge_store:domain_exists(Domain) andalso
         catch vector_knowledge_store:search(Domain, Query, K * 4, #{hybrid => false}) of
        {ok, Hits} ->
            lists:foldl(fun({Score, _Id, #{<<"source">> := Src} = Meta}, Acc) when is_map_key(Src, Docs) ->
                                M = maps:get(Src, Docs),
                                case maps:find(Src, Acc) of
                                    {ok, #{score := S}} when S >= Score -> Acc;
                                    _ -> Acc#{Src => #{id => Src, title => maps:get(<<"title">>, M), score => Score,
                                                       match => <<"meaning">>,
                                                       snippet => clip(maps:get(<<"text">>, Meta, <<>>)),
                                                       section => nonempty(maps:get(<<"heading">>, Meta, null)),
                                                       version => maps:get(<<"version">>, M),
                                                       tags => maps:get(<<"tags">>, M, [])}}
                                end;
                           (_, Acc) -> Acc
                        end, #{}, Hits);
        _ -> #{}
    end.

snippet(Text, _Low, none) -> clip(Text);
snippet(Text, Low, Term) ->
    case binary:match(Low, Term) of
        {Pos, _} when byte_size(Low) =:= byte_size(Text) ->
            Start = max(0, Pos - ?SNIPPET div 3),
            Part = utf8_part(Text, Start, ?SNIPPET),
            iolist_to_binary([[<<"…"/utf8>> || Start > 0], string:trim(Part), [<<"…"/utf8>> || Start + ?SNIPPET < byte_size(Text)]]);
        _ -> clip(Text)
    end.

%% the heading the term's first place is under (Markdown)
section_at(Text, Low, Term) when is_binary(Term), byte_size(Low) =:= byte_size(Text) ->
    case binary:match(Low, Term) of
        {Pos, _} ->
            %% to the end of the match's line: a term in a heading is in that section
            End = case binary:match(Text, <<"\n">>, [{scope, {Pos, byte_size(Text) - Pos}}]) of
                {E, _} -> E;
                nomatch -> byte_size(Text)
            end,
            Before = binary:part(Text, 0, End),
            case re:run(Before, <<"(?m)^#{1,6}\\s+(.+?)\\s*#*\\s*$">>, [global, unicode, {capture, all_but_first, binary}]) of
                {match, Hs} -> hd(lists:last(Hs));
                nomatch -> null
            end;
        nomatch -> null
    end;
section_at(_, _, _) -> null.

%% Bytes From..From+Len, moved to UTF-8 character boundaries.
utf8_part(Bin, From, Len) ->
    S = boundary(Bin, min(From, byte_size(Bin))),
    E = boundary(Bin, min(S + Len, byte_size(Bin))),
    binary:part(Bin, S, E - S).

boundary(Bin, P) when P >= byte_size(Bin) -> byte_size(Bin);
boundary(Bin, P) ->
    case binary:at(Bin, P) of
        C when C band 16#C0 =:= 16#80 -> boundary(Bin, P + 1);
        _ -> P
    end.

clip(T) when is_binary(T) ->
    case byte_size(T) > ?SNIPPET of
        true -> <<(string:trim(utf8_part(T, 0, ?SNIPPET)))/binary, "…"/utf8>>;
        false -> T
    end;
clip(_) -> <<>>.

nonempty(<<>>) -> null;
nonempty(X) -> X.

round4(F) -> round(F * 10000) / 10000.

%% -- helpers -----------------------------------------------------------------------------

with_text(Domain, Id, Meta, Version) ->
    case file:read_file(version_file(persistent_term:get({?MODULE, dir}), Domain, Id, Version)) of
        {ok, T} when Version =:= map_get(<<"version">>, Meta) -> {ok, Meta#{<<"text">> => T}};
        {ok, T} ->
            V = [X || #{<<"version">> := N} = X <- maps:get(<<"versions">>, Meta, []), N =:= Version],
            {ok, maps:merge(maps:with([<<"id">>, <<"domain">>, <<"title">>, <<"format">>], Meta),
                            #{<<"version">> => Version, <<"current_version">> => maps:get(<<"version">>, Meta),
                              <<"text">> => T, <<"saved">> => case V of [X | _] -> X; [] -> null end})};
        {error, _} -> {error, no_such_version}
    end.

doc_dir(Dir, Domain, Id) -> filename:join([Dir, binary_to_list(Domain), binary_to_list(Id)]).
meta_file(Dir, Domain, Id) -> filename:join(doc_dir(Dir, Domain, Id), "doc.json").
version_file(Dir, Domain, Id, V) -> filename:join(doc_dir(Dir, Domain, Id), "v" ++ integer_to_list(V) ++ ".txt").

valid_domain(D) ->
    vector_knowledge_store:valid_domain_name(D)
        orelse throw({invalid, <<"domain: a-z, 0-9, _ and -, at most 64 characters">>}).

need_text(K, M, Max) ->
    case maps:get(K, M, undefined) of
        B when is_binary(B) ->
            case string:trim(B) of
                <<>> -> throw({invalid, <<(atom_to_binary(K))/binary, " is empty">>});
                T when byte_size(T) =< Max -> T;
                _ -> throw({invalid, iolist_to_binary([atom_to_binary(K), " is longer than ", integer_to_list(Max)])})
            end;
        _ -> throw({invalid, <<(atom_to_binary(K))/binary, " is needed">>})
    end.

text_field(K, M, Default) ->
    case maps:get(K, M, Default) of
        B when is_binary(B), byte_size(B) =< ?MAX_TEXT -> B;
        B when is_binary(B) -> throw({invalid, <<"the text is larger than 20 MB">>});
        _ -> throw({invalid, <<(atom_to_binary(K))/binary, " must be a string">>})
    end.

format(markdown) -> markdown;
format(text) -> text;
format(<<"markdown">>) -> markdown;
format(<<"text">>) -> text;
format(_) -> throw({invalid, <<"format: markdown or text">>}).

tags(L) when is_list(L), length(L) =< 32 ->
    lists:usort([string:trim(T) || T <- L, is_binary(T), string:trim(T) =/= <<>>, byte_size(T) =< 64]);
tags(_) -> throw({invalid, <<"tags: a list of at most 32 strings">>}).

metadata(M) when is_map(M) -> M;
metadata(_) -> throw({invalid, <<"metadata must be an object">>}).

%% "Pump X200: Maintenance" -> "pump-x200-maintenance.md"
slug(Title, Format) ->
    Ascii = << <<C>> || <<C>> <= string:lowercase(Title) >>,
    S0 = re:replace(Ascii, <<"[^a-z0-9]+">>, <<"-">>, [global, {return, binary}]),
    S1 = string:trim(S0, both, "-"),
    S = case S1 of <<>> -> <<"document">>; _ -> binary:part(S1, 0, min(100, byte_size(S1))) end,
    <<(string:trim(S, trailing, "-"))/binary, (case format(Format) of markdown -> <<".md">>; text -> <<".txt">> end)/binary>>.

unique_id(Domain, Id) ->
    case ets:member(?TAB, {Domain, Id}) of
        false -> Id;
        true -> unique_id(Domain, Id, 2)
    end.
unique_id(Domain, Id, N) ->
    Ext = filename:extension(Id),
    C = <<(filename:rootname(Id))/binary, "-", (integer_to_binary(N))/binary, Ext/binary>>,
    case ets:member(?TAB, {Domain, C}) of false -> C; true -> unique_id(Domain, Id, N + 1) end.

atomize_edit(E) ->
    maps:from_list([{binary_to_existing_atom(K), V} || {K, V} <- maps:to_list(E),
                                                         lists:member(K, [<<"op">>, <<"text">>, <<"section">>, <<"find">>,
                                                                          <<"replace">>, <<"all">>, <<"title">>,
                                                                          <<"tags">>, <<"metadata">>])]).

emit(Type, Domain, Data) ->
    _ = catch eagent_events:emit(Type, Domain, Data),
    ok.

fmt(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

now_ms() -> erlang:system_time(millisecond).
