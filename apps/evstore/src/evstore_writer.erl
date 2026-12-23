%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% evstore_writer.erl — the one process that writes events (spec §10.2).
%%
%% Write path, per day directory (<dir>/YYYY-MM-DD/, UTC, by arrival):
%%   1. append/1 assigns each event its seq (per day, from 1) and buffers it.
%%   2. Group commit: when the mailbox is empty (or 1,000 events wait), the
%%      buffer becomes one WAL frame, the WAL is datasynced, and only then
%%      are the callers answered. Under load, appends that arrive during a
%%      sync form the next batch; at rest each append is written at once.
%%   3. The events join the open block. At 4,096 events or 60 s it is
%%      sealed: compressed into one frame of the current segment
%%      (seg-NNNN.dat, rolled at 256 MB), its entry appended to blocks.idx
%%      and given to evstore_index, then the WAL is truncated.
%% A record is {Seq, Time, Event}: Time is the event's OCSF time (ms), or
%% its arrival time when it has none.
%%
%% Start-up recovery: torn tails are truncated; blocks the index misses (a
%% seal cut short, a damaged or lost blocks.idx) are indexed again
%% (evstore_recover); the WAL's records not yet sealed become the open
%% block again, those already in a block dropped by seq; earlier days'
%% WALs are sealed.
%%
%% Settings (evstore app env): seal_events (4096), seal_ms (60000),
%% batch_events (1000), segment_bytes (268435456), max_event_bytes (65536);
%% clock_offset_ms (0, tests only).
-module(evstore_writer).
-behaviour(gen_server).

-export([start_link/1, today/0, now_ms/0, day_of/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

start_link(Dir) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Dir, []).

%% -- gen_server -------------------------------------------------------------------

init(undefined) ->
    logger:warning("[evstore] no events directory configured (ANTODON_EVENTS_DIR): events are not stored"),
    {ok, #{dir => undefined}};
init(Dir) ->
    process_flag(trap_exit, true),
    ok = filelib:ensure_path(Dir),
    case lock(Dir) of
        ok -> init_store(Dir);
        {locked, Pid} ->
            logger:error("[evstore] ~s is in use by another Antodon node (OS process ~s): not starting a second "
                         "writer, which would lose events", [Dir, Pid]),
            {stop, {store_in_use, Pid}}
    end.

init_store(Dir) ->
    S0 = #{dir => Dir,
           seal_events => env(seal_events, 4096), seal_ms => env(seal_ms, 60_000),
           batch_events => env(batch_events, 1000), segment_bytes => env(segment_bytes, 256 * 1024 * 1024),
           max_event_bytes => env(max_event_bytes, 65536),
           buf => [], buf_n => 0, waiters => [], open => [], open_n => 0, seal_ref => undefined},
    Today = today(),
    %% earlier days left with WAL records (a stop or crash before midnight)
    [seal_leftover(D, S0) || D <- days(Dir), D < Today],
    S1 = open_day(Today, S0),
    ok = evstore_index:pin(Today),
    {ok, start_seal_timer(S1)}.

handle_call({append, _}, _From, #{dir := undefined} = S) ->
    {reply, {error, no_store}, S};
handle_call({append, Events}, From, S) ->
    case records(Events, S) of
        {ok, Recs0} ->
            S1 = rollover(S),
            {Recs, Seqs, S2} = number(Recs0, S1),
            S3 = S2#{waiters := [{From, Seqs} | maps:get(waiters, S2)]},
            noreply(maybe_flush(buffer(Recs, S3)));
        {error, _} = E ->
            {reply, E, S}
    end;
handle_call(seal, _From, #{dir := undefined} = S) ->
    {reply, {error, no_store}, S};
handle_call(seal, _From, S) ->
    S1 = seal(flush(rollover(S))),
    {reply, ok, S1};
handle_call(open_records, _From, #{dir := undefined} = S) ->
    {reply, [], S};
handle_call(open_records, _From, #{day := Day, open := Open} = S) ->
    reply({Day, lists:reverse(Open)}, S);
handle_call(status, _From, #{dir := undefined} = S) ->
    {reply, #{dir => null}, S};
handle_call(status, _From, S) ->
    #{dir := Dir, day := Day, next_seq := Next, open_n := OpenN, buf_n := BufN, seg_no := Seg,
      seg_size := Size} = S,
    reply(#{dir => list_to_binary(Dir), day => Day, next_seq => Next, open_block_events => OpenN,
            buffered_events => BufN, segment => Seg, segment_bytes => Size}, S);
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_request}, S}.

handle_cast({append, _}, #{dir := undefined} = S) ->
    {noreply, S};
handle_cast({append, Events}, S) ->
    case records(Events, S) of
        {ok, Recs0} ->
            S1 = rollover(S),
            {Recs, _Seqs, S2} = number(Recs0, S1),
            noreply(maybe_flush(buffer(Recs, S2)));
        {error, Why} ->
            evstore:count(invalid, length(Events)),
            logger:warning("[evstore] events refused: ~0p", [Why]),
            noreply(S)
    end;
handle_cast(_Msg, S) ->
    noreply(S).

%% the mailbox is empty: write what waits (group commit)
handle_info(timeout, #{dir := undefined} = S) ->
    {noreply, S};
handle_info(timeout, S) ->
    noreply(flush(S));
handle_info({timeout, Ref, seal}, #{seal_ref := Ref} = S) ->
    noreply(start_seal_timer(seal(flush(rollover(S#{seal_ref := undefined})))));
handle_info(_Msg, S) ->
    noreply(S).

terminate(_Reason, #{dir := undefined}) -> ok;
terminate(_Reason, #{dir := Dir} = S) ->
    %% what waits goes to the WAL; the open block stays there until the next start
    _ = flush(S),
    _ = file:delete(filename:join(Dir, "LOCK")),
    ok.

%% One writer per store: <dir>/LOCK holds the OS process of the node that
%% writes it. Another live Erlang VM in it: refused (two writers on one store
%% lose events: found when a lab test started a second node beside the
%% first). A lock left by a node that died is taken over.
lock(Dir) ->
    File = filename:join(Dir, "LOCK"),
    Me = os:getpid(),
    case file:read_file(File) of
        {ok, B} ->
            Pid = string:trim(binary_to_list(B)),
            case Pid =/= Me andalso alive_vm(Pid) of
                true -> {locked, Pid};
                false -> file:write_file(File, Me)
            end;
        {error, enoent} -> file:write_file(File, Me);
        {error, Why} -> logger:warning("[evstore] cannot read ~s: ~0p", [File, Why]), file:write_file(File, Me)
    end.

alive_vm(Pid) ->
    case file:read_file("/proc/" ++ Pid ++ "/cmdline") of
        {ok, Cmd} -> binary:match(Cmd, [<<"beam">>, <<"erlexec">>]) =/= nomatch;
        _ -> false
    end.

code_change(_Old, S, _Extra) -> {ok, S}.

%% -- Time ---------------------------------------------------------------------

-spec now_ms() -> integer().
now_ms() -> os:system_time(millisecond) + env(clock_offset_ms, 0).

-spec today() -> binary().
today() -> day_of(now_ms()).

-spec day_of(integer()) -> binary().
day_of(Ms) ->
    {{Y, M, D}, _} = calendar:system_time_to_universal_time(Ms, millisecond),
    iolist_to_binary(io_lib:format("~4..0B-~2..0B-~2..0B", [Y, M, D])).

%% -- Buffer, WAL, group commit -------------------------------------------------

%% Events → records (seq assigned later), or why the whole call is refused.
records(Events, #{max_event_bytes := Max}) when is_list(Events) ->
    Now = now_ms(),
    check(Events, 1, Max, Now, []);
records(_, _) ->
    {error, {invalid, not_a_list}}.

check([], _I, _Max, _Now, Acc) -> {ok, lists:reverse(Acc)};
check([E | Rest], I, Max, Now, Acc) when is_map(E) ->
    case erlang:external_size(E) =< Max of
        true ->
            T = case evstore_terms:time(E) of undefined -> Now; Time -> Time end,
            check(Rest, I + 1, Max, Now, [{T, E} | Acc]);
        false -> {error, {invalid, I, too_large}}
    end;
check([_ | _], I, _Max, _Now, _Acc) ->
    {error, {invalid, I, not_a_map}}.

number(TimedEvents, #{next_seq := Next} = S) ->
    {Recs, Last} = lists:mapfoldl(fun({T, E}, Seq) -> {{Seq, T, E}, Seq + 1} end, Next, TimedEvents),
    {Recs, lists:seq(Next, Last - 1), S#{next_seq := Last}}.

buffer(Recs, #{buf := B, buf_n := N} = S) ->
    S#{buf := lists:reverse(Recs, B), buf_n := N + length(Recs)}.

maybe_flush(#{buf_n := N, batch_events := Max} = S) when N >= Max -> flush(S);
maybe_flush(S) -> S.

%% The buffer as one WAL frame, synced; then answer the callers and move the
%% records into the open block.
flush(#{buf_n := 0} = S) -> S;
flush(#{buf := B, waiters := Ws, wal := Wal} = S) ->
    Recs = lists:reverse(B),
    S1 = S#{buf := [], buf_n := 0, waiters := []},
    case evstore_seg:append(Wal, evstore_seg:frame({wal, Recs})) of
        {ok, _, _} ->
            [gen_server:reply(From, {ok, Seqs}) || {From, Seqs} <- lists:reverse(Ws)],
            evstore:count(stored, length(Recs)),
            maybe_seal(to_open(Recs, S1));
        {error, Why} ->
            logger:error("[evstore] writing the WAL failed, ~b events lost: ~0p", [length(Recs), Why]),
            evstore:count(lost, length(Recs)),
            [gen_server:reply(From, {error, {write_failed, Why}}) || {From, _} <- Ws],
            S1
    end.

to_open(Recs, #{open := O, open_n := N} = S) ->
    S1 = S#{open := lists:reverse(Recs, O), open_n := N + length(Recs)},
    case N of
        0 -> start_seal_timer(S1);
        _ -> S1
    end.

noreply(#{buf_n := N} = S) when N > 0 -> {noreply, S, 0};
noreply(S) -> {noreply, S}.

reply(R, #{buf_n := N} = S) when N > 0 -> {reply, R, S, 0};
reply(R, S) -> {reply, R, S}.

%% -- Sealing ------------------------------------------------------------------

maybe_seal(#{open_n := N, seal_events := Max} = S) when N >= Max -> seal(S);
maybe_seal(S) -> S.

seal(#{open_n := 0} = S) -> S;
seal(#{open := O} = S0) ->
    Recs = lists:reverse(O),
    case write_block(Recs, S0) of
        {ok, S1} ->
            ok = truncate(maps:get(wal, S1), 0),
            cancel_seal_timer(S1#{open := [], open_n := 0, sealed_seq := last_seq(Recs)});
        {error, Why} ->
            %% the records stay in the WAL and the open block; next seal retries
            logger:error("[evstore] sealing a block failed: ~0p", [Why]),
            S0
    end.

%% The block into the segment, its entry into blocks.idx and the index.
write_block(Recs, S0) ->
    Frame = evstore_seg:frame({block, Recs}, [compressed]),
    S = roll_segment(iolist_size(Frame), S0),
    #{day := Day, seg := Seg, seg_no := SegNo, seg_size := Size, idx := Idx} = S,
    case evstore_seg:append(Seg, Frame) of
        {ok, Off, Len} ->
            Entry = evstore_index:entry(Day, SegNo, {Off, Len}, Recs),
            case evstore_seg:append(Idx, evstore_seg:frame(Entry)) of
                {ok, _, _} ->
                    ok = evstore_index:add(Entry),
                    {ok, S#{seg_size := Size + Len}};
                {error, _} = E -> E
            end;
        {error, _} = E -> E
    end.

roll_segment(Need, #{seg_size := Size, segment_bytes := Max} = S) when Size > 0, Size + Need > Max ->
    #{seg := Old, seg_no := N, ddir := DDir} = S,
    ok = file:close(Old),
    {ok, New} = open_file(seg_path(DDir, N + 1)),
    S#{seg := New, seg_no := N + 1, seg_size := 0};
roll_segment(_, S) -> S.

start_seal_timer(#{open_n := N, seal_ref := undefined, seal_ms := Ms} = S) when N > 0 ->
    S#{seal_ref := erlang:start_timer(Ms, self(), seal)};
start_seal_timer(S) -> S.

cancel_seal_timer(#{seal_ref := undefined} = S) -> S;
cancel_seal_timer(#{seal_ref := Ref} = S) ->
    _ = erlang:cancel_timer(Ref),
    S#{seal_ref := undefined}.

%% -- Days ---------------------------------------------------------------------

%% A new UTC day: what waits and the open block go to the old day, then the
%% new day starts at seq 1.
rollover(#{day := Day} = S) ->
    case today() of
        Day -> S;
        New ->
            S1 = seal(flush(S)),
            close_day(S1),
            S2 = open_day(New, cancel_seal_timer(S1)),
            ok = evstore_index:pin(New),
            S2
    end.

%% Open (or create) a day's files and recover them; the WAL's unsealed
%% records become the open block.
open_day(Day, #{dir := Dir} = S) ->
    DDir = filename:join(Dir, Day),
    ok = filelib:ensure_path(DDir),
    {Entries, Idx} = recover_index(DDir, Day),
    SegNos = seg_numbers(DDir),
    SegNo = max(1, lists:max([0 | SegNos])),
    %% blocks the index misses (a seal cut short, a damaged or lost index)
    Recovered = evstore_recover:segments(DDir, Day, Entries, Idx, SegNos),
    {ok, Seg} = open_file(seg_path(DDir, SegNo)),
    {ok, SegSize} = file:position(Seg, eof),
    [ok = evstore_index:add(E) || E <- Recovered],
    Sealed = lists:max([0 | [L || #{last_seq := L} <- Entries ++ Recovered]]),
    {ok, Wal} = open_file(filename:join(DDir, "wal")),
    WalRecs = [R || {S1, _, _} = R <- recover_wal(Wal), S1 > Sealed],
    Next = lists:max([Sealed | [Q || {Q, _, _} <- WalRecs]]) + 1,
    S#{day => Day, ddir => DDir, wal => Wal, seg => Seg, seg_no => SegNo, seg_size => SegSize,
       idx => Idx, next_seq => Next, sealed_seq => Sealed,
       open := lists:reverse(WalRecs), open_n := length(WalRecs)}.

close_day(#{wal := Wal, seg := Seg, idx := Idx}) ->
    [file:close(F) || F <- [Wal, Seg, Idx]],
    ok.

%% An earlier day left with WAL records: seal them into that day.
seal_leftover(Day, S0) ->
    S1 = open_day(Day, S0),
    S2 = seal(S1),
    close_day(S2),
    ok.

%% blocks.idx: truncate a torn tail; its entries.
recover_index(DDir, Day) ->
    Path = filename:join(DDir, "blocks.idx"),
    {ok, Frames, Valid} = evstore_seg:scan_file(Path),
    {ok, Idx} = open_file(Path),
    ok = truncate(Idx, Valid),
    {[E || {_, _, #{day := D} = E} <- Frames, D =:= Day], Idx}.

%% The WAL's records; a torn tail is cut off.
recover_wal(Wal) ->
    {ok, Size} = file:position(Wal, eof),
    Bin = case file:pread(Wal, 0, Size) of eof -> <<>>; {ok, B} -> B end,
    {Frames, Valid} = evstore_seg:scan(Bin),
    ok = truncate(Wal, Valid),
    lists:append([Recs || {_, _, {wal, Recs}} <- Frames]).

%% -- Files --------------------------------------------------------------------

open_file(Path) ->
    file:open(Path, [read, write, raw, binary]).

truncate(Fd, At) ->
    {ok, Size} = file:position(Fd, eof),
    case Size > At of
        true ->
            {ok, At} = file:position(Fd, At),
            ok = file:truncate(Fd),
            ok = file:datasync(Fd);
        false -> ok
    end.

seg_path(DDir, N) ->
    filename:join(DDir, io_lib:format("seg-~4..0B.dat", [N])).

seg_numbers(DDir) ->
    case file:list_dir(DDir) of
        {ok, Names} ->
            [list_to_integer(N) || Name <- Names,
                                   {match, [N]} <- [re:run(Name, "^seg-(\\d+)\\.dat$", [{capture, [1], list}])]];
        _ -> []
    end.

days(Dir) ->
    case file:list_dir(Dir) of
        {ok, Names} ->
            lists:sort([list_to_binary(N) || N <- Names,
                                             re:run(N, "^\\d{4}-\\d{2}-\\d{2}$", [{capture, none}]) =:= match]);
        _ -> []
    end.

last_seq(Recs) -> lists:max([Q || {Q, _, _} <- Recs]).

env(K, D) -> application:get_env(evstore, K, D).
