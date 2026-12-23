%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% evstore_crash_test.erl — kill -9 at random moments (spec NFR-08, R0
%% W3.4): a separate Erlang OS process appends events and prints each
%% acknowledged seq; it is killed mid-write or mid-seal; the store is
%% reopened on the same files. Every acknowledged event must be there,
%% exactly once, with its own content, and seqs must have no gaps.
-module(evstore_crash_test).
-include_lib("eunit/include/eunit.hrl").

-define(ROUNDS, 5).

kill_test_() ->
    {timeout, 180, fun kill_rounds/0}.

kill_rounds() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/evstore_crash_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    os:putenv("ANTODON_EVENTS_DIR", Dir),
    try
        lists:foldl(fun(Round, AckedSoFar) ->
                        Acked = max(AckedSoFar, child_until_killed(Dir, 300 + rand:uniform(1200))),
                        Stored = check(Dir),
                        io:format(user, "~n[evstore crash] round ~b: acknowledged up to ~b, stored ~b~n",
                                  [Round, Acked, Stored]),
                        ?assert(Stored >= Acked),
                        Stored
                    end, 0, lists:seq(1, ?ROUNDS))
    after
        os:unsetenv("ANTODON_EVENTS_DIR"),
        file:del_dir_r(Dir)
    end.

%% Start a child node writing to Dir; kill -9 it after Ms; the highest
%% seq it reported as acknowledged.
child_until_killed(Dir, Ms) ->
    Ebin = filename:dirname(code:which(evstore)),
    Code = lists:flatten(io_lib:format(
        "application:set_env(evstore, seal_events, 64), ok = evstore:init_counters(), "
        "{ok, _} = evstore_index:start_link(~p), {ok, _} = evstore_writer:start_link(~p), "
        "#{next_seq := Next} = evstore:status(), "
        "io:format(\"pid ~~s~~n\", [os:getpid()]), "
        "L = fun Loop(N) -> "
        "  {ok, Seqs} = evstore:append([#{<<\"n\">> => N + I, <<\"time\">> => 1} || I <- lists:seq(0, 19)]), "
        "  io:format(\"acked ~~b~~n\", [lists:last(Seqs)]), Loop(N + 20) end, "
        "L(Next).", [Dir, Dir])),
    Port = open_port({spawn_executable, os:find_executable("erl")},
                     [{args, ["-noshell", "-pa", Ebin, "-eval", Code]}, {line, 1024}, binary, exit_status, use_stdio]),
    Pid = receive {Port, {data, {eol, <<"pid ", P/binary>>}}} -> P after 20_000 -> error(child_did_not_start) end,
    T0 = erlang:monotonic_time(millisecond),
    Acked0 = collect(Port, T0 + Ms, 0),
    os:cmd("kill -9 " ++ binary_to_list(Pid)),
    Acked = drain(Port, Acked0),
    Acked.

collect(Port, Until, Max) ->
    Left = max(0, Until - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, {eol, <<"acked ", N/binary>>}}} -> collect(Port, Until, max(Max, binary_to_integer(N)));
        {Port, {data, _}} -> collect(Port, Until, Max)
    after Left -> Max
    end.

drain(Port, Max) ->
    receive
        {Port, {data, {eol, <<"acked ", N/binary>>}}} -> drain(Port, max(Max, binary_to_integer(N)));
        {Port, {data, _}} -> drain(Port, Max);
        {Port, {exit_status, _}} -> Max
    after 5000 -> Max
    end.

%% Reopen the store and check every record: seqs 1..N once each, and each
%% event's n is its seq. Returns N.
check(Dir) ->
    ok = evstore:init_counters(),
    {ok, I} = evstore_index:start_link(Dir), unlink(I),
    {ok, W} = evstore_writer:start_link(Dir), unlink(W),
    try
        Day = evstore_writer:today(),
        Sealed = lists:append([element(2, {ok, _} = evstore:read_block(E)) || E <- evstore_index:entries(Day)]),
        {Day, Open} = evstore:open_records(),
        Recs = Sealed ++ Open,
        Seqs = [S || {S, _, _} <- Recs],
        N = length(Seqs),
        ?assertEqual(lists:seq(1, N), lists:sort(Seqs)),
        [?assertEqual({S, S}, {S, maps:get(<<"n">>, E)}) || {S, _, E} <- Recs],
        N
    after
        gen_server:stop(W), gen_server:stop(I)
    end.
