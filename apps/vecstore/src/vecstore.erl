%% vecstore.erl — eagent's vector store: named stores of vectors with their
%% metadata, searched by meaning, by words, or both.
%%
%% One process per store (registered under the store's name) owns its ETS
%% tables and makes every change; searches read the tables in the caller,
%% so they never wait behind a write or behind each other.
%%
%%   rows (4 partitions, by the id's hash)  {Id, Vector, Meta, Words, Len}
%%   post                                   {Word, Id, Count, Len}  (a bag)
%%   df                                     {Word, Texts}, and
%%                                          {'$n', Texts, TotalLength}
%%
%% Vectors are kept unit length and packed (vecstore_file:pack/1): a
%% similarity is one dot product. The words are those of the metadata's
%% <<"text">> (vecstore_text). A store over ?PARALLEL_FROM entries is
%% searched one process per partition.
%%
%% Changes reach the store's snapshot within save_delay_ms, at sync/1, and
%% when the store stops (vecstore_file).
-module(vecstore).
-behaviour(gen_server).

-export([start_link/1, create_store/1, stop_store/1, list_stores/0, dir/0,
         insert/4, delete/2, sync/1,
         search/3, search/4, search_text/3, search_text/4,
         get_all_vectors/1, get_stats/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(PARTS, 4).
-define(PARALLEL_FROM, 2000).
-define(RRF_K, 60).

-record(st, {name :: atom(), dim = 0 :: non_neg_integer(), dirty = false :: boolean(),
             timer = undefined :: undefined | reference()}).

%%% -- API ----------------------------------------------------------------

-spec create_store(atom()) -> {ok, pid()} | {error, term()}.
create_store(Name) when is_atom(Name) ->
    supervisor:start_child(vecstore_sup, [Name]).

-spec stop_store(atom()) -> ok | {error, not_found}.
stop_store(Name) ->
    case whereis(Name) of
        undefined -> {error, not_found};
        Pid -> supervisor:terminate_child(vecstore_sup, Pid)
    end.

%% The stores running now.
-spec list_stores() -> [atom()].
list_stores() ->
    lists:sort([N || {_, Pid, _, _} <- supervisor:which_children(vecstore_sup), is_pid(Pid),
                     {registered_name, N} <- [erlang:process_info(Pid, registered_name)]]).

%% Where the stores' snapshots are.
-spec dir() -> file:filename().
dir() -> vecstore_file:dir().

start_link(Name) ->
    gen_server:start_link({local, Name}, ?MODULE, Name, []).

%% Add or replace an entry. Every vector of a store has the same length.
-spec insert(atom(), binary(), [number()], map()) -> ok | {error, term()}.
insert(Name, Id, Vector, Meta) when is_binary(Id), is_list(Vector), Vector =/= [], is_map(Meta) ->
    gen_server:call(Name, {insert, Id, Vector, Meta}, 30000);
insert(_, _, _, _) ->
    {error, badarg}.

-spec delete(atom(), binary()) -> ok.
delete(Name, Id) ->
    gen_server:call(Name, {delete, Id}, 30000).

%% Write the snapshot now.
-spec sync(atom()) -> ok | {error, term()}.
sync(Name) ->
    gen_server:call(Name, sync, 60000).

%% The K entries nearest to Vector: [{Id, Meta, CosineDistance}], nearest
%% first. With Opts #{text => Query} the nearest and the best matches for
%% Query's words are ranked together (reciprocal rank fusion), each hit
%% still with its cosine distance.
-spec search(atom(), [number()], pos_integer()) -> {ok, [{binary(), map(), float()}]} | {error, term()}.
search(Name, Vector, K) ->
    search(Name, Vector, K, #{}).

-spec search(atom(), [number()], pos_integer(), map()) -> {ok, [{binary(), map(), float()}]} | {error, term()}.
search(Name, Vector, K, Opts) when is_list(Vector), is_integer(K), K > 0 ->
    with_tables(Name, fun(T) ->
        Q = vecstore_file:pack(Vector),
        case dim(T) of
            D when D > 0, byte_size(Q) =/= 4 * D -> {error, {dimension_mismatch, D, byte_size(Q) div 4}};
            _ ->
                F = filter(Opts),
                case maps:get(text, Opts, undefined) of
                    Text when is_binary(Text), Text =/= <<>> -> {ok, hybrid(T, Q, Text, K, F)};
                    _ -> {ok, [{Id, M, 1 - S} || {S, Id, M} <- nearest(T, Q, K, F)]}
                end
        end
    end);
search(_, _, _, _) ->
    {error, badarg}.

%% The K best matches for Query's words alone: [{Id, Meta, Bm25}], best first.
-spec search_text(atom(), binary(), pos_integer()) -> {ok, [{binary(), map(), float()}]} | {error, term()}.
search_text(Name, Query, K) ->
    search_text(Name, Query, K, #{}).

%% Opts: filter => fun((Id, Meta) -> boolean()), as for search/4.
-spec search_text(atom(), binary(), pos_integer(), map()) -> {ok, [{binary(), map(), float()}]} | {error, term()}.
search_text(Name, Query, K, Opts) ->
    F = filter(Opts),
    with_tables(Name, fun(T) -> {ok, [{Id, meta(T, Id), S} || {S, Id} <- keywords(T, Query, K, F)]} end).

%% Opts filter => fun((Id, Meta) -> boolean()): only the entries it admits are ranked, so the
%% K returned are the K best of those (filtering after ranking would let the others take places).
filter(#{filter := F}) when is_function(F, 2) -> F;
filter(_) -> fun(_, _) -> true end.

%% Every entry's metadata: {ok, #{Id => #{metadata => Meta}}}.
-spec get_all_vectors(atom()) -> {ok, #{binary() => #{metadata := map()}}} | {error, term()}.
get_all_vectors(Name) ->
    with_tables(Name, fun(T) ->
        {ok, maps:from_list([{Id, #{metadata => M}} || P <- parts(T), {Id, _, M, _, _} <- ets:tab2list(P)])}
    end).

-spec get_stats(atom()) -> {ok, map()} | {error, term()}.
get_stats(Name) ->
    with_tables(Name, fun(T) ->
        Words = ets:info(maps:get(df, T), size) - 1,
        Bytes = lists:sum([ets:info(Tab, memory) || Tab <- all_tabs(T)]) * erlang:system_info(wordsize),
        {ok, #{name => Name, vectors => count(T), dimension => dim(T), words => max(Words, 0),
               memory_bytes => Bytes, file => list_to_binary(vecstore_file:path(Name))}}
    end).

%%% -- the store's process --------------------------------------------------

init(Name) ->
    process_flag(trap_exit, true),
    T = tables(Name),
    Opts = [named_table, protected, {read_concurrency, true}],
    [ets:new(Tab, [set | Opts]) || Tab <- parts(T)],
    ets:new(maps:get(post, T), [bag | Opts]),
    ets:new(maps:get(df, T), [set | Opts]),
    ets:new(maps:get(meta, T), [set | Opts]),
    ets:insert(maps:get(df, T), {'$n', 0, 0}),
    case vecstore_file:load(Name) of
        {ok, Dim, Rows} ->
            ets:insert(maps:get(meta, T), {dim, Dim}),
            [add(T, Id, P, M) || {Id, P, M} <- Rows],
            {ok, #st{name = Name, dim = Dim}};
        {error, R} ->
            %% never start empty over a store that could not be read: its
            %% next save would hide it
            logger:error("[vecstore] ~s not started: ~p", [Name, R]),
            {stop, {unreadable, R}}
    end.

handle_call({insert, Id, Vector, Meta}, _From, #st{dim = Dim} = S) ->
    P = vecstore_file:pack(Vector),
    D = byte_size(P) div 4,
    case Dim =:= 0 orelse Dim =:= D of
        true ->
            T = tables(S#st.name),
            remove(T, Id),
            add(T, Id, P, Meta),
            ets:insert(maps:get(meta, T), {dim, D}),
            {reply, ok, changed(S#st{dim = D})};
        false ->
            {reply, {error, {dimension_mismatch, Dim, D}}, S}
    end;
handle_call({delete, Id}, _From, S) ->
    case remove(tables(S#st.name), Id) of
        true -> {reply, ok, changed(S)};
        false -> {reply, ok, S}
    end;
handle_call(sync, _From, S) ->
    {Reply, S1} = save(S),
    {reply, Reply, S1};
handle_call(_, _From, S) ->
    {reply, {error, unknown_request}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info(save, S) ->
    {_, S1} = save(S#st{timer = undefined}),
    {noreply, S1};
handle_info(_, S) ->
    {noreply, S}.

terminate(_, S) ->
    _ = save(S),
    ok.

changed(#st{timer = undefined} = S) ->
    Delay = application:get_env(vecstore, save_delay_ms, 2000),
    S#st{dirty = true, timer = erlang:send_after(Delay, self(), save)};
changed(S) ->
    S#st{dirty = true}.

save(#st{dirty = false} = S) ->
    {ok, S};
save(#st{name = Name, dim = Dim, timer = Tm} = S) ->
    _ = Tm =/= undefined andalso erlang:cancel_timer(Tm),
    T = tables(Name),
    Rows = [{Id, P, M} || Part <- parts(T), {Id, P, M, _, _} <- ets:tab2list(Part)],
    case vecstore_file:save(Name, Dim, Rows) of
        ok -> {ok, S#st{dirty = false, timer = undefined}};
        {error, R} = E ->
            logger:warning("[vecstore] ~s: the snapshot could not be written: ~p", [Name, R]),
            {E, changed(S#st{timer = undefined})}
    end.

%% Index and keep one entry (the process only).
add(T, Id, P, Meta) ->
    {Counts, Len} = case maps:get(<<"text">>, Meta, <<>>) of
        Text when is_binary(Text) -> vecstore_text:counts(Text);
        _ -> {#{}, 0}
    end,
    ets:insert(part(T, Id), {Id, P, Meta, maps:keys(Counts), Len}),
    Post = maps:get(post, T), Df = maps:get(df, T),
    maps:foreach(fun(W, C) ->
                     ets:insert(Post, {W, Id, C, Len}),
                     ets:update_counter(Df, W, 1, {W, 0})
                 end, Counts),
    ets:update_counter(Df, '$n', [{2, 1}, {3, Len}]).

%% Forget one entry; whether it was there (the process only).
remove(T, Id) ->
    Part = part(T, Id),
    case ets:lookup(Part, Id) of
        [{_, _, _, Words, Len}] ->
            Post = maps:get(post, T), Df = maps:get(df, T),
            [begin
                 ets:match_delete(Post, {W, Id, '_', '_'}),
                 case ets:update_counter(Df, W, -1) of 0 -> ets:delete(Df, W); _ -> ok end
             end || W <- Words],
            ets:update_counter(Df, '$n', [{2, -1}, {3, -Len}]),
            ets:delete(Part, Id),
            true;
        [] ->
            false
    end.

%%% -- searching (in the caller) -------------------------------------------

%% A reader finds the tables by name; a store that never ran has none (and
%% no atoms are made for it).
with_tables(Name, F) ->
    try F(tables(Name, fun list_to_existing_atom/1))
    catch error:badarg -> {error, {no_store, Name}}
    end.

%% [{Similarity, Id, Meta}] of the K nearest, nearest first.
nearest(T, Q, K, F) ->
    Scan = fun(Part) -> ets:foldl(fun({Id, P, M, _, _}, Top) ->
                                      case F(Id, M) of
                                          true -> keep(K, {dot(Q, P), Id, M}, Top);
                                          false -> Top
                                      end
                                  end, [], Part) end,
    Tops = case count(T) >= ?PARALLEL_FROM of
        true -> pmap(Scan, parts(T));
        false -> [Scan(P) || P <- parts(T)]
    end,
    lists:sublist(lists:sort(fun({A, _, _}, {B, _, _}) -> A >= B end, lists:append(Tops)), K).

%% The top K so far, ascending, so the weakest is first to go.
keep(K, X, Top) when length(Top) < K ->
    lists:sort(fun({A, _, _}, {B, _, _}) -> A =< B end, [X | Top]);
keep(_, {S, _, _} = X, [{Min, _, _} | Rest]) when S > Min ->
    lists:sort(fun({A, _, _}, {B, _, _}) -> A =< B end, [X | Rest]);
keep(_, _, Top) ->
    Top.

pmap(F, L) ->
    Me = self(),
    Refs = [begin R = make_ref(), spawn_link(fun() -> Me ! {R, F(X)} end), R end || X <- L],
    [receive {R, V} -> V end || R <- Refs].

dot(A, B) -> dot(A, B, 0.0).
dot(<<X:32/float-little, A/binary>>, <<Y:32/float-little, B/binary>>, S) -> dot(A, B, S + X * Y);
dot(_, _, S) -> S.

%% [{Bm25, Id}] of the K best, best first.
keywords(T, Query, K, F) ->
    Df = maps:get(df, T), Post = maps:get(post, T),
    [{'$n', N, Total}] = ets:lookup(Df, '$n'),
    Avg = case N of 0 -> 0.0; _ -> Total / N end,
    Words = lists:usort(vecstore_text:terms(Query)),
    Scores = lists:foldl(fun(W, Acc) ->
        case ets:lookup(Df, W) of
            [{_, D}] when N >= 10, 2 * D > N -> Acc;          %% in most texts: says little
            [{_, D}] ->
                lists:foldl(fun({_, Id, C, Len}, A) ->
                                maps:update_with(Id, fun(S) -> S + vecstore_text:bm25(C, D, N, Len, Avg) end,
                                                 vecstore_text:bm25(C, D, N, Len, Avg), A)
                            end, Acc, ets:lookup(Post, W));
            [] -> Acc
        end
    end, #{}, Words),
    lists:sublist(lists:sort(fun({A, _}, {B, _}) -> A >= B end,
                             [{S, Id} || {Id, S} <- maps:to_list(Scores), F(Id, meta(T, Id))]), K).

%% Meaning and words ranked together: each list's rank r gives 1 / (60 + r).
hybrid(T, Q, Text, K, F) ->
    Deep = max(3 * K, 20),
    ByMeaning = [Id || {_, Id, _} <- nearest(T, Q, Deep, F)],
    ByWords = [Id || {_, Id} <- keywords(T, Text, Deep, F)],
    Fused = lists:foldl(fun({Rank, Id}, A) -> maps:update_with(Id, fun(S) -> S + rrf(Rank) end, rrf(Rank), A) end,
                        #{}, ranked(ByMeaning) ++ ranked(ByWords)),
    Best = lists:sublist(lists:sort(fun({_, A}, {_, B}) -> A >= B end, maps:to_list(Fused)), K),
    [{Id, M, 1 - dot(Q, P)} || {Id, _} <- Best, [{_, P, M, _, _}] <- [ets:lookup(part(T, Id), Id)]].

ranked(Ids) -> lists:zip(lists:seq(1, length(Ids)), Ids).
rrf(Rank) -> 1 / (?RRF_K + Rank).

meta(T, Id) ->
    case ets:lookup(part(T, Id), Id) of [{_, _, M, _, _}] -> M; [] -> #{} end.

count(T) ->
    [{'$n', N, _}] = ets:lookup(maps:get(df, T), '$n'),
    N.

dim(T) ->
    case ets:lookup(maps:get(meta, T), dim) of [{dim, D}] -> D; [] -> 0 end.

%%% -- the tables' names ----------------------------------------------------

tables(Name) ->
    tables(Name, fun list_to_atom/1).

tables(Name, A) ->
    N = atom_to_list(Name),
    #{parts => [A("vecstore:" ++ N ++ ":rows" ++ integer_to_list(I)) || I <- lists:seq(0, ?PARTS - 1)],
      post => A("vecstore:" ++ N ++ ":post"),
      df => A("vecstore:" ++ N ++ ":df"),
      meta => A("vecstore:" ++ N ++ ":meta")}.

parts(T) -> maps:get(parts, T).
part(T, Id) -> lists:nth(1 + erlang:phash2(Id, ?PARTS), parts(T)).
all_tabs(T) -> parts(T) ++ [maps:get(post, T), maps:get(df, T), maps:get(meta, T)].
