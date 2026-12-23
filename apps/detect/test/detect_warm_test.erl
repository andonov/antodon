%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_warm_test.erl — after a restart the correlations go on from the
%% stored events: an attack split by a restart is still found, and nothing
%% already raised is raised again.
-module(detect_warm_test).
-include_lib("eunit/include/eunit.hrl").

-export([on_hit/2]).

on_hit(#{id := Id}, _Hit) -> detect_warm_test_sink ! {hit, Id}, ok.

warm_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [
        {"15 attempts before a restart, 5 after: the brute force is found", fun warm/0},
        {"without the replay the 5 alone are nothing", fun cold/0}
    ] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/warm_" ++ integer_to_list(erlang:unique_integer([positive]))),
    os:putenv("ANTODON_EVENTS_DIR", filename:join(Dir, "events")),
    ok = evstore:init_counters(),
    Pids = [begin
                case whereis(M) of undefined -> ok; Old -> gen_server:stop(Old) end,
                {ok, P} = M:start_link(filename:join(Dir, "events")), unlink(P), P
            end || M <- [evstore_index, evstore_writer]],
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    catch gen_server:stop(detect_rules),
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    os:unsetenv("ANTODON_EVENTS_DIR"),
    file:del_dir_r(Dir).

failed(Ip, T) ->
    {ok, E} = ocsf:from_record(collect_journald:record(
        #{<<"SYSLOG_IDENTIFIER">> => <<"sshd">>, <<"MESSAGE">> => <<"Failed password for root from ", Ip/binary, " port 4000 ssh2">>,
          <<"__REALTIME_TIMESTAMP">> => integer_to_binary(T * 1000), <<"__CURSOR">> => integer_to_binary(T)})),
    E.

start(Warm) ->
    catch gen_server:stop(detect_rules),
    catch unregister(detect_warm_test_sink), register(detect_warm_test_sink, self()),
    {ok, P} = detect_rules:start_link(#{on_hit => {?MODULE, on_hit}, warm => Warm}), unlink(P),
    _ = sys:get_state(detect_rules).

hits() -> receive {hit, Id} -> [Id | hits()] after 100 -> [] end.

warm() ->
    Now = erlang:system_time(millisecond),
    {ok, _} = evstore:append([failed(<<"203.0.113.70">>, Now - 120_000 + I * 1000) || I <- lists:seq(1, 15)]),
    ok = evstore:seal(),
    start(true),
    ?assertEqual([], hits()),                          %% the replay raises nothing
    ok = detect_rules:events([failed(<<"203.0.113.70">>, Now + I * 1000) || I <- lists:seq(1, 5)]),
    _ = sys:get_state(detect_rules),
    ?assertEqual([<<"antodon-r0-ssh-brute-force">>], hits()).

cold() ->
    Now = erlang:system_time(millisecond),
    {ok, _} = evstore:append([failed(<<"203.0.113.71">>, Now - 120_000 + I * 1000) || I <- lists:seq(1, 15)]),
    ok = evstore:seal(),
    start(false),
    ok = detect_rules:events([failed(<<"203.0.113.71">>, Now + I * 1000) || I <- lists:seq(1, 5)]),
    _ = sys:get_state(detect_rules),
    ?assertEqual([], hits()).
