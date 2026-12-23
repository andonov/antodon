%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_signals_test.erl — derived signals from real OCSF events (the
%% journal fixtures, mapped) into the components' metrics.
-module(detect_signals_test).
-include_lib("eunit/include/eunit.hrl").

%% A minute boundary near now, fixed for the run: device_metrics drops
%% samples older than its retention (7 days), so a fixed date made these
%% tests fail a week after they were written.
-define(T0, persistent_term:get({?MODULE, t0})).

signals_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [
        {"a minute of the SSH brute force fixture", fun brute_force_minute/0},
        {"zeros are written too", fun zeros/0},
        {"rolling windows count past the minute and forget", fun rolling/0},
        {"distinct sources over ten minutes", fun distinct/0},
        {"root processes", fun root_processes/0}
    ] end}.

setup() ->
    persistent_term:put({?MODULE, t0}, (erlang:system_time(millisecond) div 60_000 - 10) * 60_000),
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/signals_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    os:putenv("AGENTS_METRICS_DIR", Dir),
    [catch gen_server:stop(N) || N <- [device_metrics, detect_signals], whereis(N) =/= undefined],
    {ok, M} = device_metrics:start_link(), unlink(M),
    {ok, S} = detect_signals:start_link(#{timer => false}), unlink(S),
    Dir.

cleanup(Dir) ->
    [catch gen_server:stop(N) || N <- [device_metrics, detect_signals]],
    os:unsetenv("AGENTS_METRICS_DIR"),
    file:del_dir_r(Dir).

fixture_events() ->
    {ok, Bin} = file:read_file(filename:join([code:lib_dir(collect), "test", "fixtures", "ubuntu-24.04-auth.jsonl"])),
    [E || L <- binary:split(Bin, <<"\n">>, [global]), L =/= <<>>,
          {ok, E} <- [ocsf:from_record(collect_journald:record(json:decode(L)))]].

sync() -> _ = sys:get_state(detect_signals), ok.

brute_force_minute() ->
    ok = detect:events(fixture_events()),
    sync(),
    V = detect_signals:tick(?T0),
    %% failed attempts: sshd's two "Failed password" lines; its notices about
    %% them (2 invalid users, 3 PAM lines, 2 too-many) are not attempts
    ?assertEqual(2, maps:get({<<"ssh">>, <<"auth_failed_per_min">>}, V)),
    ?assertEqual(2, maps:get({<<"ssh">>, <<"auth_success_per_min">>}, V)),
    ?assertEqual(1, maps:get({<<"ssh">>, <<"distinct_src_failed_10m">>}, V)),      %% .50 (.51 never tried a password)
    %% failed privilege escalation: two by sudo, two by su
    ?assertEqual(4, maps:get({<<"accounts">>, <<"sudo_failed_per_min">>}, V)),
    %% the backdoor account's ten user and group changes
    ?assertEqual(10, maps:get({<<"accounts">>, <<"account_changes_per_h">>}, V)),
    %% and it is in the metrics, at the minute's end
    #{last := 2} = summary(<<"ssh">>, <<"auth_failed_per_min">>).

zeros() ->
    V = detect_signals:tick(?T0 + 60_000),
    ?assertEqual(0, maps:get({<<"ssh">>, <<"auth_failed_per_min">>}, V)),
    ?assertEqual(0, maps:get({<<"os-linux">>, <<"new_processes_per_min">>}, V)),
    #{last := 0} = summary(<<"ssh">>, <<"auth_failed_per_min">>).

rolling() ->
    %% the 10 account changes of the first minute are still in the hour...
    V1 = detect_signals:tick(?T0 + 120_000),
    ?assertEqual(10, maps:get({<<"accounts">>, <<"account_changes_per_h">>}, V1)),
    %% ...and gone an hour later
    V2 = detect_signals:tick(?T0 + 3_660_000),
    ?assertEqual(0, maps:get({<<"accounts">>, <<"account_changes_per_h">>}, V2)).

distinct() ->
    Fail = fun(Ip) -> #{<<"class_uid">> => 3002, <<"activity_id">> => 1, <<"status_id">> => 2,
                        <<"src_endpoint">> => #{<<"ip">> => Ip}, <<"message">> => <<"Failed password for root from ", Ip/binary>>,
                        <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => <<"ssh">>}}} end,
    Base = ?T0 + 7_200_000,
    [begin
         ok = detect:events([Fail(<<"192.0.2.", (integer_to_binary(N))/binary>>), Fail(<<"192.0.2.1">>)]),
         sync(),
         detect_signals:tick(Base + N * 60_000)
     end || N <- lists:seq(1, 12)],
    V = detect_signals:tick(Base + 13 * 60_000),
    %% the last ten minutes: .4 to .12 and .1
    ?assertEqual(10, maps:get({<<"ssh">>, <<"distinct_src_failed_10m">>}, V)).

root_processes() ->
    P = fun(Uid) -> #{<<"class_uid">> => 1007, <<"activity_id">> => 1,
                      <<"process">> => #{<<"user">> => #{<<"name">> => <<"x">>, <<"uid_numeric">> => Uid}},
                      <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => <<"os-linux">>,
                                                             <<"record_type">> => <<"process_started">>}}} end,
    ok = detect:events([P(0), P(0), P(1000)]),
    sync(),
    V = detect_signals:tick(?T0 + 9_000_000),
    ?assertEqual(3, maps:get({<<"os-linux">>, <<"new_processes_per_min">>}, V)),
    ?assertEqual(2, maps:get({<<"os-linux">>, <<"new_root_processes_per_min">>}, V)).

summary(Device, Metric) ->
    {ok, S} = device_metrics:summary(Device, Metric, #{window_ms => 10 * 365 * 86_400_000}),
    S.

%% A distinct signal holds at most 10,000 values a minute, and still reads
%% as far out of any range.
distinct_capped_test_() ->
    {setup, fun() ->
                case whereis(detect_signals) of undefined -> ok; Old -> gen_server:stop(Old) end,
                {ok, P} = detect_signals:start_link(#{timer => false}), unlink(P)
            end,
     fun(_) -> gen_server:stop(detect_signals) end,
     fun(_) -> ?_test(begin
         Fail = fun(I) -> #{<<"class_uid">> => 3002, <<"activity_id">> => 1, <<"status_id">> => 2,
                            <<"message">> => <<"Failed password for root">>,
                            <<"src_endpoint">> => #{<<"ip">> => integer_to_binary(I)},
                            <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => <<"ssh">>}}} end,
         [ok = detect:events([Fail(I) || I <- lists:seq(B, B + 999)]) || B <- lists:seq(1, 30_000, 1000)],
         _ = sys:get_state(detect_signals),
         {memory, Bytes} = process_info(whereis(detect_signals), memory),
         ?assert(Bytes < 20 * 1024 * 1024),
         V = detect_signals:tick(1_792_900_060_000),
         ?assertEqual(10_000, maps:get({<<"ssh">>, <<"distinct_src_failed_10m">>}, V)),
         ?assertEqual(30_000, maps:get({<<"ssh">>, <<"auth_failed_per_min">>}, V))
     end) end}.
