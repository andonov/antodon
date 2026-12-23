%% vecstore_file.erl — a store on disk: one snapshot file, <dir>/<name>.vst.
%%
%% A snapshot is one Erlang term, {vecstore, 1, Dim, [{Id, Vector, Meta}]},
%% each Vector unit length and packed as 32-bit little-endian floats. It is
%% written to a temporary file and renamed, so a crash leaves the old one.
%%
%% Earlier versions of eagent kept stores in two other formats; a store
%% found in one of them is read once, written as a snapshot, and the old
%% file renamed <file>.migrated (kept, never read again):
%%   <name>.evs   {evs, 1, Dim, [{Id, Vector, Meta}]}, vectors as above
%%   <name>.dets  a DETS set of {vector_record, Id, [float()], Meta, _, _}
-module(vecstore_file).

-export([dir/0, path/1, load/1, save/3, pack/1, unpack/1]).

-type row() :: {binary(), binary(), map()}.
-export_type([row/0]).

%% Where snapshots live: AGENTS_VECTORDB_DIR, else the app's dir.
-spec dir() -> file:filename().
dir() ->
    case os:getenv("AGENTS_VECTORDB_DIR") of
        D when is_list(D), D =/= "" -> D;
        _ -> application:get_env(vecstore, dir, "data/vectordb")
    end.

path(Name) ->
    filename:join(dir(), atom_to_list(Name) ++ ".vst").

%% The store's rows and dimension (0 until a vector is added).
-spec load(atom()) -> {ok, non_neg_integer(), [row()]} | {error, term()}.
load(Name) ->
    Base = filename:join(dir(), atom_to_list(Name)),
    case file:read_file(Base ++ ".vst") of
        {ok, Bin} -> snapshot(Bin);
        {error, enoent} -> import(Name, Base);
        {error, _} = E -> E
    end.

snapshot(Bin) ->
    try binary_to_term(Bin) of
        {vecstore, 1, Dim, Rows} when is_integer(Dim), is_list(Rows) -> {ok, Dim, Rows};
        _ -> {error, not_a_snapshot}
    catch _:_ -> {error, not_a_snapshot}
    end.

import(Name, Base) ->
    case {filelib:is_regular(Base ++ ".evs"), filelib:is_regular(Base ++ ".dets")} of
        {true, _} -> migrate(Name, Base ++ ".evs", from_evs(Base ++ ".evs"));
        {_, true} -> migrate(Name, Base ++ ".dets", from_dets(Base ++ ".dets"));
        _ -> {ok, 0, []}
    end.

migrate(Name, Old, {ok, Dim, Rows}) ->
    case save(Name, Dim, Rows) of
        ok ->
            _ = file:rename(Old, Old ++ ".migrated"),
            logger:notice("[vecstore] ~s: ~b entries read from ~s, kept as ~s",
                          [Name, length(Rows), filename:basename(Old), filename:basename(path(Name))]),
            {ok, Dim, Rows};
        {error, _} = E -> E
    end;
migrate(Name, Old, {error, R}) ->
    logger:warning("[vecstore] ~s: ~s could not be read: ~p", [Name, filename:basename(Old), R]),
    {error, {unreadable, Old, R}}.

from_evs(File) ->
    {ok, Bin} = file:read_file(File),
    try binary_to_term(Bin) of
        {evs, 1, Dim, Rows} when is_list(Rows) ->
            {ok, Dim, [{Id, V, M} || {Id, V, M} <- Rows, is_binary(V), byte_size(V) =:= 4 * Dim]};
        _ -> {error, unknown_evs}
    catch _:_ -> {error, unknown_evs}
    end.

from_dets(File) ->
    Tab = make_ref(),
    case dets:open_file(Tab, [{file, File}, {access, read}, {keypos, 2}]) of
        {ok, T} ->
            Rows = dets:foldl(fun({vector_record, Id, V, M, _, _}, Acc) when is_list(V), V =/= [] ->
                                      [{Id, pack(V), meta(M)} | Acc];
                                 (_, Acc) -> Acc
                              end, [], T),
            ok = dets:close(T),
            Dim = case Rows of [{_, P, _} | _] -> byte_size(P) div 4; [] -> 0 end,
            {ok, Dim, [R || {_, P, _} = R <- Rows, byte_size(P) =:= 4 * Dim]};
        {error, _} = E -> E
    end.

meta(M) when is_map(M) -> M;
meta(_) -> #{}.

-spec save(atom(), non_neg_integer(), [row()]) -> ok | {error, term()}.
save(Name, Dim, Rows) ->
    File = path(Name),
    Tmp = File ++ ".tmp",
    ok = filelib:ensure_dir(File),
    case file:write_file(Tmp, term_to_binary({vecstore, 1, Dim, Rows}, [{compressed, 1}])) of
        ok -> file:rename(Tmp, File);
        {error, _} = E -> E
    end.

%% A vector as unit length, packed; a zero vector stays zero.
-spec pack([number()] | binary()) -> binary().
pack(V) when is_binary(V) ->
    pack(unpack(V));
pack(V) when is_list(V) ->
    N = math:sqrt(lists:foldl(fun(X, A) -> A + X * X end, 0.0, V)),
    S = case N > 0 of true -> 1 / N; false -> 0.0 end,
    << <<(X * S):32/float-little>> || X <- V >>.

-spec unpack(binary()) -> [float()].
unpack(P) ->
    [X || <<X:32/float-little>> <= P].
