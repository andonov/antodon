%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% evstore_test.erl — the event store's write side: frames, Bloom filters,
%% terms, the writer (group commit, sealing, segments, days) and start-up
%% recovery, on real files in a temp dir.
-module(evstore_test).
-include_lib("eunit/include/eunit.hrl").

%% -- pure ----------------------------------------------------------------------

bloom_test() ->
    In = [{ip, integer_to_binary(I)} || I <- lists:seq(1, 1000)],
    B = evstore_bloom:build(In ++ In),                      %% duplicates are fine
    ?assert(lists:all(fun(T) -> evstore_bloom:member(T, B) end, In)),
    Out = [{ip, integer_to_binary(I)} || I <- lists:seq(100001, 110000)],
    FalsePos = length([T || T <- Out, evstore_bloom:member(T, B)]),
    ?assert(FalsePos < 300),                                %% ~1 % expected, 3 % allowed
    ?assertEqual(1250, evstore_bloom:size_bytes(B)),        %% 10 bits per distinct term
    Empty = evstore_bloom:build([]),
    ?assertNot(evstore_bloom:member({tok, <<"x">>}, Empty)).

terms_test() ->
    E = event(#{<<"src_endpoint">> => #{<<"ip">> => <<"203.0.113.9">>},
                <<"user">> => #{<<"name">> => <<"Root">>},
                <<"file">> => #{<<"path">> => <<"/tmp/x.sh">>,
                                <<"hashes">> => [#{<<"value">> => <<"ABCDEF">>}]},
                <<"message">> => <<"Failed password for root from 203.0.113.9 port 22 ssh2">>}),
    T = evstore_terms:terms(E),
    [?assert(lists:member(X, T)) || X <- [{ip, <<"203.0.113.9">>}, {user, <<"Root">>},
                                          {path, <<"/tmp/x.sh">>}, {hash, <<"abcdef">>},
                                          {tok, <<"failed">>}, {tok, <<"203.0.113.9">>}, {tok, <<"ssh2">>}]],
    ?assertNot(lists:member({tok, <<"22">>}, T)),             %% shorter than 3
    ?assertEqual(<<"ssh">>, evstore_terms:component(E)),
    ?assertEqual(3002, evstore_terms:class(E)),
    ?assertEqual(null, evstore_terms:component(#{})),
    %% log text that is not valid UTF-8 is still tokenised, never refused
    ?assertEqual([<<"from">>, <<"root">>, <<"\377\376xx">>],
                 evstore_terms:tokens(<<"FROM ", 255, 254, "XX Root">>)),
    [{ip, <<"10.0.0.1">>} | _] = evstore_terms:terms(event(#{<<"src_endpoint">> => #{<<"ip">> => <<"10.0.0.1">>},
                                                            <<"message">> => <<200, 201, " bad">>})).

frames_test() ->
    F1 = iolist_to_binary(evstore_seg:frame({wal, [1, 2]})),
    F2 = iolist_to_binary(evstore_seg:frame(#{a => b}, [compressed])),
    {[{0, L1, {wal, [1, 2]}}, {L1, _, #{a := b}}], Valid} = evstore_seg:scan(<<F1/binary, F2/binary>>),
    ?assertEqual(byte_size(F1) + byte_size(F2), Valid),
    %% a torn tail: the valid part ends before it
    Torn = <<F1/binary, (binary:part(F2, 0, byte_size(F2) - 3))/binary>>,
    {[_], Valid2} = evstore_seg:scan(Torn),
    ?assertEqual(byte_size(F1), Valid2),
    %% a flipped bit: the CRC catches it
    <<H:8/binary, P0, Rest/binary>> = F1,
    {[], 0} = evstore_seg:scan(<<H/binary, (P0 bxor 1), Rest/binary>>).

%% -- the writer ------------------------------------------------------------------

writer_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun appends_get_seqs/1,
        fun seals_into_indexed_blocks/1,
        fun restart_restores_open_block/1,
        fun torn_wal_tail_cut/1,
        fun seal_cut_short_recovered/1,
        fun lost_index_rebuilt/1,
        fun damaged_index_rebuilt/1,
        fun invalid_events_refused/1,
        fun day_rollover/1,
        fun leftover_wal_sealed_at_start/1,
        fun segments_roll/1,
        fun index_evicts_old_days/1,
        fun evicted_day_reads_whole/1,
        fun busy_refuses/1,
        fun retention_by_age/1,
        fun retention_by_size/1,
        fun throughput/1
    ]}.

no_store_test() ->
    os:unsetenv("ANTODON_EVENTS_DIR"),
    application:unset_env(evstore, dir),
    {ok, I} = evstore_index:start_link(undefined), unlink(I),
    {ok, W} = evstore_writer:start_link(undefined), unlink(W),
    try
        ?assertEqual({error, no_store}, evstore:append([event(#{})])),
        ?assertEqual({error, no_store}, evstore:seal())
    after
        gen_server:stop(W), gen_server:stop(I)
    end.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/evstore_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    os:putenv("ANTODON_EVENTS_DIR", Dir),
    [application:set_env(evstore, K, V) || {K, V} <- [{seal_events, 10}, {seal_ms, 600_000},
                                                      {clock_offset_ms, 0}]],
    ok = evstore:init_counters(),
    start(Dir),
    Dir.

cleanup(Dir) ->
    stop(),
    [application:unset_env(evstore, K) || K <- [seal_events, seal_ms, clock_offset_ms, segment_bytes,
                                                 index_cache_bytes, max_queue, retention_days, max_bytes,
                                                 min_days]],
    os:unsetenv("ANTODON_EVENTS_DIR"),
    file:del_dir_r(Dir).

appends_get_seqs(_Dir) ->
    ?_test(begin
        {ok, [1, 2, 3]} = evstore:append([event(#{}), event(#{}), event(#{})]),
        {ok, [4]} = evstore:append([event(#{})]),
        #{next_seq := 5, open_block_events := 4, buffered_events := 0} = evstore:status(),
        {_, Open} = evstore:open_records(),
        ?assertEqual([1, 2, 3, 4], [S || {S, _, _} <- Open]),
        %% an event without a time gets its arrival time
        {ok, [5]} = evstore:append([maps:remove(<<"time">>, event(#{}))]),
        {_, Open2} = evstore:open_records(),
        {5, T, _} = lists:last(Open2),
        ?assert(abs(T - os:system_time(millisecond)) < 5000),
        #{stored := 5} = evstore:counts()
    end).

seals_into_indexed_blocks(Dir) ->
    ?_test(begin
        Evs = [event(#{<<"src_endpoint">> => #{<<"ip">> => <<"198.51.100.", (integer_to_binary(I))/binary>>},
                       <<"message">> => <<"Failed password for user", (integer_to_binary(I))/binary>>,
                       <<"time">> => 1_000_000 + I})
               || I <- lists:seq(1, 12)],
        {ok, Seqs} = evstore:append(Evs),
        ?assertEqual(lists:seq(1, 12), Seqs),
        %% the batch passes seal_events (10): sealed whole, nothing left open;
        %% the writer answers once the WAL is synced and seals right after,
        %% so the next call to it is past the seal
        #{open_block_events := 0} = evstore:status(),
        [E] = evstore_index:entries(evstore_writer:today()),
        ?assertMatch(#{count := 12, first_seq := 1, last_seq := 12, min_time := 1_000_001,
                       max_time := 1_000_012, components := [<<"ssh">>], classes := [3002]}, E),
        #{open_block_events := 0} = evstore:status(),
        {ok, Recs} = evstore:read_block(E),
        ?assertEqual(Seqs, [S || {S, _, _} <- Recs]),
        ?assertEqual(Evs, [Ev || {_, _, Ev} <- Recs]),
        B = maps:get(bloom, E),
        ?assert(evstore_bloom:member({ip, <<"198.51.100.7">>}, B)),
        ?assert(evstore_bloom:member({tok, <<"user7">>}, B)),
        ?assertNot(evstore_bloom:member({ip, <<"192.0.2.1">>}, B)),
        %% sealed: the WAL is empty, the index is on disk
        Day = filename:join(Dir, evstore_writer:today()),
        ?assertEqual(0, filelib:file_size(filename:join(Day, "wal"))),
        {ok, [{_, _, #{first_seq := 1}}], _} = evstore_seg:scan_file(filename:join(Day, "blocks.idx")),
        %% a manual seal of a small open block
        {ok, [13, 14]} = evstore:append([event(#{}), event(#{})]),
        ok = evstore:seal(),
        ?assertEqual(2, length(evstore_index:entries(evstore_writer:today())))
    end).

restart_restores_open_block(Dir) ->
    ?_test(begin
        {ok, [1, 2, 3]} = evstore:append([event(#{}), event(#{}), event(#{})]),
        restart(Dir),
        #{next_seq := 4, open_block_events := 3} = evstore:status(),
        {ok, [4]} = evstore:append([event(#{})]),
        {_, Open} = evstore:open_records(),
        ?assertEqual([1, 2, 3, 4], [S || {S, _, _} <- Open])
    end).

torn_wal_tail_cut(Dir) ->
    ?_test(begin
        {ok, [1, 2]} = evstore:append([event(#{}), event(#{})]),
        stop(),
        Wal = filename:join([Dir, evstore_writer:today(), "wal"]),
        Good = filelib:file_size(Wal),
        ok = file:write_file(Wal, <<0, 0, 1, 0, 7, 7, 7>>, [append]),   %% a torn frame
        start(Dir),
        #{next_seq := 3, open_block_events := 2} = evstore:status(),
        ?assertEqual(Good, filelib:file_size(Wal))
    end).

%% The node died after writing a block into the segment but before its
%% index entry and the WAL truncation: the block is indexed at start and
%% its records are not replayed a second time.
seal_cut_short_recovered(Dir) ->
    ?_test(begin
        {ok, [1, 2, 3]} = evstore:append([event(#{}), event(#{}), event(#{})]),
        {Today, Open} = evstore:open_records(),
        stop(),
        DDir = filename:join(Dir, Today),
        {ok, Seg} = file:open(filename:join(DDir, "seg-0001.dat"), [read, write, raw, binary]),
        {ok, _, _} = evstore_seg:append(Seg, evstore_seg:frame({block, Open}, [compressed])),
        ok = file:close(Seg),
        start(Dir),
        [#{first_seq := 1, last_seq := 3}] = evstore_index:entries(Today),
        #{next_seq := 4, open_block_events := 0} = evstore:status(),
        {ok, [4]} = evstore:append([event(#{})])
    end).

%% blocks.idx deleted: every block of every segment is indexed again.
lost_index_rebuilt(Dir) ->
    ?_test(begin
        stop(),
        application:set_env(evstore, segment_bytes, 1500),
        start(Dir),
        [{ok, _} = evstore:append([event(#{<<"message">> => crypto:strong_rand_bytes(300)}) || _ <- lists:seq(1, 10)])
         || _ <- lists:seq(1, 3)],
        _ = evstore:status(),
        Today = evstore_writer:today(),
        Before = evstore_index:entries(Today),
        ?assertEqual(3, length(Before)),
        ?assert(length(lists:usort([S || #{seg := S} <- Before])) >= 2),
        stop(),
        ok = file:delete(filename:join([Dir, Today, "blocks.idx"])),
        start(Dir),
        After = evstore_index:entries(Today),
        ?assertEqual([{S, O, F, L} || #{seg := S, offset := O, first_seq := F, last_seq := L} <- Before],
                     [{S, O, F, L} || #{seg := S, offset := O, first_seq := F, last_seq := L} <- After]),
        #{next_seq := 31} = evstore:status()
    end).

%% blocks.idx damaged in the middle: its valid prefix stays, the rest is
%% rebuilt from the segments.
damaged_index_rebuilt(Dir) ->
    ?_test(begin
        [{ok, _} = evstore:append([event(#{}) || _ <- lists:seq(1, 10)]) || _ <- lists:seq(1, 3)],
        _ = evstore:status(),
        Today = evstore_writer:today(),
        stop(),
        Idx = filename:join([Dir, Today, "blocks.idx"]),
        {ok, [_, {Off2, _, _}, _], _} = evstore_seg:scan_file(Idx),
        {ok, Fd} = file:open(Idx, [read, write, raw, binary]),
        ok = file:pwrite(Fd, Off2 + 10, <<"garbage">>),      %% inside the second entry
        ok = file:close(Fd),
        start(Dir),
        ?assertEqual([1, 11, 21], [F || #{first_seq := F} <- evstore_index:entries(Today)]),
        #{next_seq := 31} = evstore:status()
    end).

invalid_events_refused(_Dir) ->
    ?_test(begin
        ?assertEqual({error, {invalid, 2, not_a_map}}, evstore:append([event(#{}), not_a_map])),
        Big = event(#{<<"raw_data">> => binary:copy(<<"x">>, 70_000)}),
        ?assertEqual({error, {invalid, 1, too_large}}, evstore:append([Big])),
        ?assertEqual({error, {invalid, not_a_list}}, evstore:append(event(#{}))),
        #{next_seq := 1} = evstore:status()
    end).

day_rollover(Dir) ->
    ?_test(begin
        Day1 = evstore_writer:today(),
        {ok, [1, 2]} = evstore:append([event(#{}), event(#{})]),
        application:set_env(evstore, clock_offset_ms, 86_400_000),
        Day2 = evstore_writer:today(),
        ?assertNotEqual(Day1, Day2),
        %% the first append of the new day seals the old one and starts at 1
        {ok, [1]} = evstore:append([event(#{})]),
        [#{day := Day1, count := 2}] = evstore_index:entries(Day1),
        #{day := Day2, next_seq := 2, open_block_events := 1} = evstore:status(),
        ?assert(filelib:is_dir(filename:join(Dir, Day2))),
        ?assertEqual([Day1, Day2], evstore_index:days())
    end).

leftover_wal_sealed_at_start(Dir) ->
    ?_test(begin
        Day1 = evstore_writer:today(),
        {ok, [1, 2, 3]} = evstore:append([event(#{}), event(#{}), event(#{})]),
        stop(),
        %% the node comes back the next day
        application:set_env(evstore, clock_offset_ms, 86_400_000),
        start(Dir),
        [#{day := Day1, count := 3}] = evstore_index:entries(Day1),
        ?assertEqual(0, filelib:file_size(filename:join([Dir, Day1, "wal"]))),
        #{next_seq := 1, open_block_events := 0} = evstore:status()
    end).

segments_roll(Dir) ->
    ?_test(begin
        stop(),
        application:set_env(evstore, segment_bytes, 1500),
        start(Dir),
        [{ok, _} = evstore:append([event(#{<<"message">> => crypto:strong_rand_bytes(400)}) || _ <- lists:seq(1, 10)])
         || _ <- lists:seq(1, 4)],
        _ = evstore:status(),
        Entries = evstore_index:entries(evstore_writer:today()),
        ?assertEqual(4, length(Entries)),
        Segs = lists:usort([S || #{seg := S} <- Entries]),
        ?assert(length(Segs) >= 2),
        %% every block reads back from its own segment
        ?assertEqual(lists:seq(1, 40),
                     lists:append([[S || {S, _, _} <- element(2, evstore:read_block(E))] || E <- Entries]))
    end).

index_evicts_old_days(Dir) ->
    ?_test(begin
        %% four days with one block each, the clock moving forward
        [begin
             application:set_env(evstore, clock_offset_ms, N * 86_400_000),
             {ok, _} = evstore:append([event(#{}) || _ <- lists:seq(1, 10)])
         end || N <- [0, 1, 2, 3]],
        [D0, D1, D2, D3] = evstore_index:days(),
        Loaded = fun() -> lists:sort(maps:keys(evstore_index:loaded())) end,
        %% a budget that holds everything: today and yesterday stay, older load on use
        restart(Dir),
        ?assertEqual([D2, D3], Loaded()),
        [_] = evstore_index:entries(D0),
        ?assertEqual([D0, D2, D3], Loaded()),
        %% a budget that holds nothing: pinned days go too (one budget for all
        %% days), but the day being read is kept until another is asked for
        stop(),
        application:set_env(evstore, index_cache_bytes, 1),
        start(Dir),
        ?assertEqual([], Loaded()),
        [_] = evstore_index:entries(D0),
        ?assertEqual([D0], Loaded()),
        [_] = evstore_index:entries(D1),
        ?assertEqual([D1], Loaded()),
        [_] = evstore_index:entries(D3),
        ?assertEqual([D3], Loaded())
    end).

%% Today's entries evicted, then a new block: a read still sees all of
%% today's blocks (the day loads whole from blocks.idx, not just the new one).
evicted_day_reads_whole(Dir) ->
    ?_test(begin
        stop(),
        application:set_env(evstore, index_cache_bytes, 1),
        start(Dir),
        {ok, _} = evstore:append([event(#{}) || _ <- lists:seq(1, 10)]),
        {ok, _} = evstore:append([event(#{}) || _ <- lists:seq(1, 10)]),
        _ = evstore:status(),
        Today = evstore_writer:today(),
        ?assertEqual([1, 11], [F || #{first_seq := F} <- evstore_index:entries(Today)]),
        {ok, _} = evstore:append([event(#{}) || _ <- lists:seq(1, 10)]),
        _ = evstore:status(),
        ?assertEqual([1, 11, 21], [F || #{first_seq := F} <- evstore_index:entries(Today)])
    end).

%% Five days of events; retention 3 days: the two oldest go, their index
%% entries leave memory, queries no longer see them.
retention_by_age(Dir) ->
    ?_test(begin
        [begin
             application:set_env(evstore, clock_offset_ms, N * 86_400_000),
             {ok, _} = evstore:append([event(#{<<"time">> => os:system_time(millisecond) + N * 86_400_000})
                                       || _ <- lists:seq(1, 10)])
         end || N <- [0, 1, 2, 3, 4]],
        _ = evstore:status(),
        [D0, D1, D2, D3, D4] = evstore_index:days(),
        start_retention(Dir, [{retention_days, 3}]),
        %% it checks at start
        #{deleted := Deleted, days_kept := 3, effective_days := 3, short := false, oldest_day := D2} =
            evstore_retention:status(),
        ?assertEqual([D0, D1], [D || #{day := D, reason := age} <- Deleted]),
        ?assertEqual([D2, D3, D4], evstore_index:days()),
        ?assertNot(filelib:is_dir(filename:join(Dir, D0))),
        ?assertEqual([], [D || D <- maps:keys(evstore_index:loaded()), D =:= D0 orelse D =:= D1]),
        {ok, #{events := Es}} = evstore:query(#{from => 0, to => os:system_time(millisecond) + 10 * 86_400_000},
                                              #{limit => 1000}),
        ?assertEqual([D2, D3, D4], lists:usort([D || #{day := D} <- Es]))
    end).

%% Over the size cap: oldest days go first; today stays even when it
%% alone is over; retention below min_days is flagged short.
retention_by_size(Dir) ->
    ?_test(begin
        [begin
             application:set_env(evstore, clock_offset_ms, N * 86_400_000),
             {ok, _} = evstore:append([event(#{<<"message">> => crypto:strong_rand_bytes(500)}) || _ <- lists:seq(1, 10)])
         end || N <- [0, 1, 2]],
        _ = evstore:status(),
        [D0, D1, D2] = evstore_index:days(),
        DayBytes = lists:max([filelib:file_size(filename:join([Dir, D, "seg-0001.dat"])) || D <- [D0, D1, D2]]),
        start_retention(Dir, [{max_bytes, 2 * DayBytes + 2 * DayBytes div 3}, {min_days, 7}]),
        #{deleted := [#{day := D0, reason := size}], days_kept := 2, short := true} = evstore_retention:status(),
        #{deleted := [], days_kept := 2} = evstore_retention:run(),
        start_retention(Dir, [{max_bytes, 1}]),
        #{deleted := [#{day := D1, reason := size}], days_kept := 1, oldest_day := D2} = evstore_retention:status(),
        ?assert(filelib:is_dir(filename:join(Dir, D2)))
    end).

busy_refuses(_Dir) ->
    ?_test(begin
        application:set_env(evstore, max_queue, -1),
        ?assertEqual({error, busy}, evstore:append([event(#{}), event(#{})])),
        ?assertEqual({error, busy}, evstore:append_async([event(#{})])),
        #{busy := 3} = evstore:counts()
    end).

throughput(_Dir) ->
    {timeout, 120, ?_test(begin
        application:set_env(evstore, seal_events, 4096),
        Ev = event(#{<<"message">> => <<"Failed password for invalid user admin from 203.0.113.9 port 51022 ssh2">>,
                     <<"src_endpoint">> => #{<<"ip">> => <<"203.0.113.9">>}}),
        Parent = self(),
        T0 = erlang:monotonic_time(millisecond),
        %% 8 collectors, 50 batches of 50 each: 20,000 events
        Pids = [spawn_link(fun() ->
                    [{ok, _} = evstore:append(lists:duplicate(50, Ev)) || _ <- lists:seq(1, 50)],
                    Parent ! {done, self()}
                end) || _ <- lists:seq(1, 8)],
        [receive {done, P} -> ok end || P <- Pids],
        Ms = max(1, erlang:monotonic_time(millisecond) - T0),
        #{stored := 20000} = evstore:counts(),
        Rate = 20000 * 1000 div Ms,
        io:format(user, "~n[evstore] 20000 events in ~b ms: ~b events/s~n", [Ms, Rate]),
        ?assert(Rate > 2000)                                 %% NFR-03, with margin
    end)}.

%% -- helpers -------------------------------------------------------------------

start_retention(Dir, Env) ->
    [application:set_env(evstore, K, V) || {K, V} <- Env],
    case whereis(evstore_retention) of undefined -> ok; Old -> gen_server:stop(Old) end,
    {ok, P} = evstore_retention:start_link(Dir),
    unlink(P),
    _ = sys:get_state(evstore_retention),
    ok.


event(Extra) ->
    maps:merge(#{<<"class_uid">> => 3002, <<"severity_id">> => 1, <<"time">> => os:system_time(millisecond),
                 <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => <<"ssh">>}}}, Extra).

start(Dir) ->
    {ok, I} = evstore_index:start_link(Dir), unlink(I),
    {ok, W} = evstore_writer:start_link(Dir), unlink(W),
    ok.

stop() ->
    [catch gen_server:stop(N) || N <- [evstore_retention, evstore_writer, evstore_index], whereis(N) =/= undefined],
    ok.

restart(Dir) ->
    stop(),
    start(Dir).
