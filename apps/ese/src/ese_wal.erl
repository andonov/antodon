%% ese_wal.erl
%% A partition's store as a write-ahead log (ese_store's backend wal): the partition's
%% ETS table holds the data, and every change is first appended to an append-only log
%% (disk_log) on disk, then applied to the table, then answered. One writer per partition
%% does it, and writes what came in while it was writing as one append: a group commit.
%% At open the log is replayed into the table; past wal_compact_records records it is
%% written anew from the table (compaction).
%%
%% Records: {put, Objects} | {delete, Keys} | {prune, NowNs}.
%% Settings: wal_sync (fsync after each append: survives a machine's crash, not only the
%% node's; default false, as dets), wal_compact_records (default 200,000).
-module(ese_wal).

-export([start_link/2, append/2, stop/1]).
-export([init/2]).

-define(MAX_BATCH, 2000).

name(N) -> list_to_atom("ese_wal_" ++ integer_to_list(N)).

%% the writer of partition N, its table Tab: the log replayed into it first
start_link(N, Tab) ->
    proc_lib:start_link(?MODULE, init, [N, Tab]).

%% a change, on disk and in the table before it answers
append(N, Record) ->
    Ref = monitor(process, name(N)),
    name(N) ! {append, Record, self(), Ref},
    receive
        {Ref, ok} -> demonitor(Ref, [flush]), ok;
        {'DOWN', Ref, _, _, Why} -> error({wal_down, N, Why})
    end.

stop(N) ->
    case whereis(name(N)) of
        undefined -> ok;
        Pid -> Ref = monitor(process, Pid), Pid ! stop, receive {'DOWN', Ref, _, _, _} -> ok end
    end.

init(N, Tab) ->
    register(name(N), self()),
    {ok, Dir} = application:get_env(ese, store_dir),
    File = filename:join(Dir, "partition-" ++ integer_to_list(N) ++ ".wal"),
    ok = filelib:ensure_dir(File),
    Log = open_log(N, File),
    Count = replay(Log, Tab, start, 0),
    proc_lib:init_ack({ok, self()}),
    loop(#{n => N, tab => Tab, log => Log, file => File, count => Count}).

open_log(N, File) ->
    {ok, Log} = case disk_log:open([{name, {?MODULE, N}}, {file, File}, {type, halt}, {format, internal},
                                    {repair, true}]) of
        {ok, L} -> {ok, L};
        {repaired, L, _, _} -> {ok, L}
    end,
    Log.

replay(Log, Tab, Cont, Count) ->
    case disk_log:chunk(Log, Cont) of
        eof -> Count;
        {Cont1, Recs} -> [apply_rec(Tab, R) || R <- Recs], replay(Log, Tab, Cont1, Count + length(Recs));
        {Cont1, Recs, _Bad} -> [apply_rec(Tab, R) || R <- Recs], replay(Log, Tab, Cont1, Count + length(Recs))
    end.

apply_rec(Tab, {put, Objs}) -> true = ets:insert(Tab, Objs);
apply_rec(Tab, {delete, Keys}) -> [ets:delete(Tab, K) || K <- Keys], true;
apply_rec(Tab, {prune, NowNs}) ->
    _ = ets:select_delete(Tab, [{{{cmd, '_', '_'}, '_', '$1'}, [{'<', '$1', NowNs}], [true]}]),
    true.

%% one append for everything that came in meanwhile: a group commit
loop(#{log := Log, tab := Tab, count := C} = S) ->
    receive
        {append, R, From, Ref} ->
            Batch = drain([{R, From, Ref}], ?MAX_BATCH),
            Recs = [Rec || {Rec, _, _} <- Batch],
            ok = disk_log:log_terms(Log, Recs),
            _ = application:get_env(ese, wal_sync, false) andalso disk_log:sync(Log),
            [apply_rec(Tab, Rec) || Rec <- Recs],
            [F ! {Rf, ok} || {_, F, Rf} <- Batch],
            S1 = S#{count := C + length(Recs)},
            loop(compact(S1));
        stop ->
            ok = disk_log:close(Log)
    end.

drain(Acc, 0) -> lists:reverse(Acc);
drain(Acc, N) ->
    receive {append, R, From, Ref} -> drain([{R, From, Ref} | Acc], N - 1)
    after 0 -> lists:reverse(Acc)
    end.

%% past wal_compact_records records, the log written anew from the table: every change
%% is applied to the table before it is answered, so the table is all of it
compact(#{count := C, n := N, tab := Tab, log := Log, file := File} = S) ->
    case C > application:get_env(ese, wal_compact_records, 200_000) of
        false -> S;
        true ->
            Tmp = File ++ ".compact",
            _ = file:delete(Tmp),
            {ok, New} = disk_log:open([{name, {?MODULE, compact, N}}, {file, Tmp}, {type, halt}, {format, internal}]),
            Objs = ets:tab2list(Tab),
            ok = chunks(New, Objs),
            ok = disk_log:sync(New),
            ok = disk_log:close(New),
            ok = disk_log:close(Log),
            ok = file:rename(Tmp, File),
            S#{log := open_log(N, File), count := (length(Objs) + 999) div 1000}
    end.

chunks(_Log, []) -> ok;
chunks(Log, Objs) ->
    {Batch, Rest} = lists:split(min(1000, length(Objs)), Objs),
    ok = disk_log:log(Log, {put, Batch}),
    chunks(Log, Rest).
