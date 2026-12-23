%%% device_metrics_test.erl
-module(device_metrics_test).
-include_lib("eunit/include/eunit.hrl").

store_test_() ->
    {foreach, fun start/0, fun stop/1, [
        fun record_and_list/0,
        fun payload_forms/0,
        fun bad_input_rejected/0,
        fun summary_stats/0,
        fun recent_since_and_limit/0,
        fun late_sample_keeps_newest_last/0,
        fun max_samples_drops_oldest/0,
        fun retention_drops_old/0,
        fun max_series_refused/0,
        fun many_devices/0
    ]}.

start() ->
    {ok, Pid} = device_metrics:start_link(), unlink(Pid), Pid.

stop(Pid) ->
    gen_server:stop(Pid),
    [application:unset_env(agents, K) || K <- [metrics_max_series, metrics_max_samples, metrics_retention_ms]].

%% Two readings at distinct times: two at the same millisecond are one sample (the newer),
%% which a fast machine produced with `undefined` (now) and failed this test on main's CI.
record_and_list() ->
    T = erlang:system_time(millisecond),
    ?assertEqual({ok, #{stored => 2, rejected => []}},
                 device_metrics:record(<<"pump-1">>, #{<<"pressure_bar">> => 5.2, <<"temp_c">> => 41}, T - 1000)),
    {ok, _} = device_metrics:record(<<"pump-1">>, #{<<"pressure_bar">> => 5.4}, T),
    ?assertMatch([#{device := <<"pump-1">>, metrics := 2, samples := 3}], device_metrics:list_devices()),
    ?assertMatch([#{metric := <<"pressure_bar">>, samples := 2, last_value := 5.4},
                  #{metric := <<"temp_c">>, samples := 1, last_value := 41}],
                 device_metrics:list_metrics(<<"pump-1">>)),
    ?assertEqual([], device_metrics:list_metrics(<<"nope">>)).

%% devices next to each other in the ordered keys: each lists only its own
%% metrics, in order; an id that is a prefix of another is a device of its own
many_devices() ->
    T = erlang:system_time(millisecond),
    [{ok, _} = device_metrics:record(D, #{<<"b">> => 1, <<"a">> => 2, <<"c">> => 3}, T - 1000)
     || D <- [<<"sat-2">>, <<"sat-1">>, <<"sat-10">>, <<"sat-3">>]],
    {ok, _} = device_metrics:record(<<"sat-1">>, #{<<"a">> => 5}, T),
    ?assertEqual([<<"sat-1">>, <<"sat-10">>, <<"sat-2">>, <<"sat-3">>],
                 [maps:get(device, D) || D <- device_metrics:list_devices()]),
    ?assertMatch([#{device := <<"sat-1">>, metrics := 3, samples := 4} | _], device_metrics:list_devices()),
    ?assertMatch([#{metric := <<"a">>, samples := 2, last_value := 5}, #{metric := <<"b">>}, #{metric := <<"c">>}],
                 device_metrics:list_metrics(<<"sat-1">>)),
    ?assertEqual(3, length(device_metrics:list_metrics(<<"sat-10">>))),
    ?assert(device_metrics:known_device(<<"sat-3">>)),
    ?assertNot(device_metrics:known_device(<<"sat-4">>)),
    ?assertNot(device_metrics:known_device(<<"sat">>)).

payload_forms() ->
    ?assertEqual({ok, 1792104000000, #{<<"p">> => 1}},
                 device_metrics:parse_payload(<<"{\"ts\":1792104000000,\"metrics\":{\"p\":1}}">>)),
    ?assertEqual({ok, 1792104000000, #{<<"p">> => 1}},
                 device_metrics:parse_payload(<<"{\"ts\":1792104000,\"p\":1}">>)),           %% seconds
    ?assertEqual({ok, 1792104000000, #{<<"p">> => 1}},
                 device_metrics:parse_payload(<<"{\"timestamp\":\"2026-10-15T22:40:00Z\",\"p\":1}">>)),
    ?assertEqual({ok, undefined, #{<<"p">> => 1, <<"q">> => 2.5}},
                 device_metrics:parse_payload(<<"{\"p\":1,\"q\":2.5}">>)),
    ?assertEqual({error, invalid_json}, device_metrics:parse_payload(<<"{nope">>)),
    ?assertEqual({error, payload_not_an_object}, device_metrics:parse_payload(<<"[1,2]">>)),
    ?assertEqual({error, invalid_timestamp}, device_metrics:parse_payload(<<"{\"ts\":\"soon\",\"p\":1}">>)).

bad_input_rejected() ->
    ?assertEqual({error, invalid_device_id}, device_metrics:record(<<"../etc">>, #{<<"p">> => 1}, undefined)),
    {ok, #{stored := 1, rejected := Rejected}} =
        device_metrics:record(<<"pump-1">>, #{<<"ok">> => 1, <<"text">> => <<"high">>,
                                              <<"flag">> => true, <<"bad name!">> => 2}, undefined),
    ?assertEqual(lists:sort([#{metric => <<"bad name!">>, reason => invalid_metric_name},
                             #{metric => <<"flag">>, reason => not_a_number},
                             #{metric => <<"text">>, reason => not_a_number}]),
                 lists:sort(Rejected)).

summary_stats() ->
    Now = erlang:system_time(millisecond),
    %% 1.0, 2.0, 3.0 one minute apart: slope 1.0 per minute
    [{ok, _} = device_metrics:record(<<"d">>, #{<<"m">> => V}, Now - (3 - I) * 60_000)
     || {I, V} <- [{0, 1.0}, {1, 2.0}, {2, 3.0}]],
    {ok, S} = device_metrics:summary(<<"d">>, <<"m">>, #{window_ms => 3_600_000}),
    ?assertMatch(#{count := 3, min := 1.0, max := 3.0, mean := 2.0, first := 1.0, last := 3.0,
                   slope_per_min := 1.0}, S),
    ?assertEqual(0.8165, maps:get(stddev, S)),
    ?assertEqual({error, no_data}, device_metrics:summary(<<"d">>, <<"m">>, #{window_ms => 1000})).

recent_since_and_limit() ->
    Now = erlang:system_time(millisecond),
    [{ok, _} = device_metrics:record(<<"d">>, #{<<"m">> => N}, Now - (10 - N) * 1000) || N <- lists:seq(1, 10)],
    ?assertEqual([8, 9, 10], [V || {_, V} <- device_metrics:recent(<<"d">>, <<"m">>, #{limit => 3})]),
    ?assertEqual([9, 10], [V || {_, V} <- device_metrics:recent(<<"d">>, <<"m">>, #{since => Now - 1500})]).

late_sample_keeps_newest_last() ->
    Now = erlang:system_time(millisecond),
    {ok, _} = device_metrics:record(<<"d">>, #{<<"m">> => 2}, Now),
    {ok, _} = device_metrics:record(<<"d">>, #{<<"m">> => 1}, Now - 5000),   %% arrives late
    ?assertMatch([#{last_value := 2, last_ts := Now, samples := 2}], device_metrics:list_metrics(<<"d">>)),
    ?assertEqual([1, 2], [V || {_, V} <- device_metrics:recent(<<"d">>, <<"m">>, #{})]).

max_samples_drops_oldest() ->
    application:set_env(agents, metrics_max_samples, 5),
    T = erlang:system_time(millisecond) - 1000,
    [{ok, _} = device_metrics:record(<<"d">>, #{<<"m">> => N}, T + N) || N <- lists:seq(1, 8)],
    ?assertEqual([4, 5, 6, 7, 8], [V || {_, V} <- device_metrics:recent(<<"d">>, <<"m">>, #{})]),
    ?assertMatch([#{samples := 5}], device_metrics:list_metrics(<<"d">>)).

retention_drops_old() ->
    application:set_env(agents, metrics_retention_ms, 60_000),
    Now = erlang:system_time(millisecond),
    {ok, _} = device_metrics:record(<<"d">>, #{<<"m">> => 1}, Now - 120_000),
    {ok, _} = device_metrics:record(<<"d">>, #{<<"m">> => 2}, Now),
    ?assertEqual([2], [V || {_, V} <- device_metrics:recent(<<"d">>, <<"m">>, #{})]),
    ?assertMatch([#{samples := 1}], device_metrics:list_metrics(<<"d">>)).

max_series_refused() ->
    application:set_env(agents, metrics_max_series, 2),
    {ok, #{stored := 2}} = device_metrics:record(<<"d">>, #{<<"a">> => 1, <<"b">> => 1}, undefined),
    ?assertEqual({ok, #{stored => 0, rejected => [#{metric => <<"c">>, reason => too_many_series}]}},
                 device_metrics:record(<<"d">>, #{<<"c">> => 1}, undefined)),
    %% existing series still accept samples
    ?assertMatch({ok, #{stored := 1}}, device_metrics:record(<<"d">>, #{<<"a">> => 2}, undefined)),
    %% the refusal is not silent: counted, for the dashboard (series_status/0)
    #{series := 2, max_series := 2, refused := R} = device_metrics:series_status(),
    ?assert(R >= 1).

%% -- agent tool -----------------------------------------------------------

tool_test_() ->
    {setup,
     fun() ->
         {ok, M} = device_metrics:start_link(), unlink(M),
         {ok, T} = agent_tools:start_link(#{}), unlink(T),
         Now = erlang:system_time(millisecond),
         [{ok, _} = device_metrics:record(<<"pump-1">>, #{<<"pressure_bar">> => V}, Now - (5 - I) * 60_000)
          || {I, V} <- lists:zip(lists:seq(1, 5), [5.0, 5.5, 6.0, 6.5, 7.0])],
         [M, T]
     end,
     fun(Pids) -> [gen_server:stop(P) || P <- Pids] end,
     [fun tool_list_devices/0, fun tool_summary/0, fun tool_recent/0, fun tool_unknown_names/0,
      fun tool_summary_all/0]}.

tool_list_devices() ->
    #{<<"devices">> := [#{<<"device">> := <<"pump-1">>}]} = tool(#{<<"operation">> => <<"list_devices">>}).

tool_summary() ->
    S = tool(#{<<"operation">> => <<"summary">>, <<"device">> => <<"pump-1">>,
               <<"metric">> => <<"pressure_bar">>, <<"window_minutes">> => 30}),
    ?assertMatch(#{<<"count">> := 5, <<"max">> := 7.0, <<"last">> := 7.0, <<"slope_per_min">> := 0.5}, S).

tool_recent() ->
    #{<<"samples">> := Samples} = tool(#{<<"operation">> => <<"recent">>, <<"device">> => <<"pump-1">>,
                                         <<"metric">> => <<"pressure_bar">>, <<"limit">> => 2}),
    ?assertEqual([6.5, 7.0], [maps:get(<<"value">>, X) || X <- Samples]).

tool_unknown_names() ->
    ?assertMatch({error, {unknown_device, <<"pump-9">>, #{<<"available_devices">> := [<<"pump-1">>]}}},
                 agent_tools:execute_tool(device_metrics, #{<<"operation">> => <<"list_metrics">>,
                                                            <<"device">> => <<"pump-9">>})),
    ?assertMatch({error, {unknown_metric, <<"rpm">>, #{<<"available_metrics">> := [#{<<"metric">> := <<"pressure_bar">>}]}}},
                 agent_tools:execute_tool(device_metrics, #{<<"operation">> => <<"summary">>,
                                                            <<"device">> => <<"pump-1">>,
                                                            <<"metric">> => <<"rpm">>})).

%% summary without a metric: every metric of the device, each with its name.
tool_summary_all() ->
    {ok, _} = device_metrics:record(<<"pump-1">>, #{<<"temp_c">> => 41}, erlang:system_time(millisecond)),
    #{<<"device">> := <<"pump-1">>, <<"metrics">> := Ms} =
        tool(#{<<"operation">> => <<"summary">>, <<"device">> => <<"pump-1">>, <<"window_minutes">> => 30}),
    ByName = maps:from_list([{maps:get(<<"metric">>, M), M} || M <- Ms]),
    ?assertMatch(#{<<"pressure_bar">> := #{<<"last">> := 7.0, <<"count">> := 5},
                   <<"temp_c">> := #{<<"last">> := 41, <<"count">> := 1}}, ByName).

tool(Args) ->
    {ok, Json} = agent_tools:execute_tool(device_metrics, Args),
    jsx:decode(Json, [return_maps]).

%% -- persistence --------------------------------------------------------------

persist_test_() ->
    {foreach,
     fun() ->
         Dir = filename:join(element(2, file:get_cwd()),
                             "_build/test/metrics_" ++ integer_to_list(erlang:unique_integer([positive]))),
         os:putenv("AGENTS_METRICS_DIR", Dir),
         Dir
     end,
     fun(Dir) ->
         catch gen_server:stop(device_metrics),
         os:unsetenv("AGENTS_METRICS_DIR"),
         application:unset_env(agents, metrics_retention_ms),
         file:del_dir_r(Dir)
     end,
     [fun(_) -> fun survives_restart/0 end,
      fun(_) -> fun shutdown_writes_snapshot/0 end,
      fun(_) -> fun retention_applied_on_restore/0 end,
      fun(Dir) -> fun() -> corrupt_snapshot_set_aside(Dir) end end,
      fun(_) -> fun unwritable_dir_is_memory_only/0 end]}.

survives_restart() ->
    start(),
    {ok, _} = device_metrics:record(<<"pump-p">>, #{<<"p">> => 5.5, <<"t">> => 40}, undefined),
    ok = device_metrics:snapshot(),
    exit(whereis(device_metrics), kill),                %% no terminate: only the snapshot counts
    wait_gone(),
    start(),
    ?assertMatch([#{metric := <<"p">>, last_value := 5.5}, #{metric := <<"t">>}],
                 device_metrics:list_metrics(<<"pump-p">>)).

shutdown_writes_snapshot() ->
    start(),
    {ok, _} = device_metrics:record(<<"pump-q">>, #{<<"p">> => 1}, undefined),
    gen_server:stop(device_metrics),
    start(),
    ?assertMatch([#{metric := <<"p">>, samples := 1}], device_metrics:list_metrics(<<"pump-q">>)).

retention_applied_on_restore() ->
    start(),
    Now = erlang:system_time(millisecond),
    {ok, _} = device_metrics:record(<<"d">>, #{<<"m">> => 1}, Now - 120_000),
    {ok, _} = device_metrics:record(<<"d">>, #{<<"m">> => 2}, Now),
    gen_server:stop(device_metrics),
    application:set_env(agents, metrics_retention_ms, 60_000),
    start(),
    timer:sleep(50),                                     %% the restore sweep
    ?assertEqual([2], [V || {_, V} <- device_metrics:recent(<<"d">>, <<"m">>, #{})]).

corrupt_snapshot_set_aside(Dir) ->
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    ok = file:write_file(filename:join(Dir, "device_metrics_samples.ets"), <<"garbage">>),
    start(),
    ?assertEqual([], device_metrics:list_devices()),
    ?assert(filelib:is_regular(filename:join(Dir, "device_metrics_samples.ets.bad"))),
    ?assertMatch({ok, #{stored := 1}}, device_metrics:record(<<"d">>, #{<<"m">> => 1}, undefined)).

unwritable_dir_is_memory_only() ->
    os:putenv("AGENTS_METRICS_DIR", "/proc/no-such-dir"),
    start(),
    ?assertMatch({ok, #{stored := 1}}, device_metrics:record(<<"d">>, #{<<"m">> => 1}, undefined)),
    ?assertEqual(ok, device_metrics:snapshot()).          %% nothing to write to: a no-op

wait_gone() ->
    case whereis(device_metrics) of
        undefined -> ok;
        _ -> timer:sleep(10), wait_gone()
    end.

%% An instance's device_metrics call without a device reads its own device;
%% an explicit device is kept; outside an instance nothing is filled in.
own_device_default_test() ->
    put(eagent_agent_id, <<"profile-pump-02">>),
    ?assertEqual(#{<<"operation">> => <<"summary">>, <<"device">> => <<"pump-02">>},
                 agent_tools:own_domain(device_metrics, #{<<"operation">> => <<"summary">>})),
    ?assertEqual(#{<<"device">> => <<"pump-07">>},
                 agent_tools:own_domain(<<"device_metrics">>, #{<<"device">> => <<"pump-07">>})),
    put(eagent_agent_id, <<"some-agent">>),
    ?assertEqual(#{}, agent_tools:own_domain(device_metrics, #{})),
    erase(eagent_agent_id).

%% A slow snapshot (in production 4 s for 1.2 million samples) no longer holds
%% up the readings: they are recorded while it is written, and a failed one
%% leaves the changes for the next.
snapshot_in_background_test_() ->
    {setup,
     fun() ->
         meck:new(ets_snapshot, [passthrough, no_link]),
         ets:new(snapshot_test_saves, [named_table, public]),
         ets:insert(snapshot_test_saves, {n, 0}),
         meck:expect(ets_snapshot, save, fun(_, _, _) ->
             N = ets:update_counter(snapshot_test_saves, n, 1),
             timer:sleep(1500),
             case N of 1 -> {error, disk_full}; _ -> ok end end),
         start()
     end,
     fun(Pid) -> stop(Pid), ets:delete(snapshot_test_saves), meck:unload(ets_snapshot) end,
     fun(Pid) -> [?_test(begin
         {ok, _} = device_metrics:record(<<"tank-1">>, #{<<"level">> => 50}, undefined),
         Pid ! snapshot,                                    %% the timer's message
         timer:sleep(100),
         {T, {ok, #{stored := 1}}} = timer:tc(fun() -> device_metrics:record(<<"tank-1">>, #{<<"level">> => 51}, undefined) end),
         ?assert(T < 500_000),                              %% recorded during the 1.5 s save
         Pid ! snapshot,                                    %% one at a time: not a second save now
         timer:sleep(1700),
         ?assertEqual([{n, 1}], ets:lookup(snapshot_test_saves, n)),
         %% the first failed: the next timer saves again
         Pid ! snapshot,
         timer:sleep(1700),
         ?assertEqual([{n, 2}], ets:lookup(snapshot_test_saves, n))
     end)] end}.
