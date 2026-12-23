%%% eagent_monitor_test.erl — proactive monitoring
%%%
%%% Real profiles, metrics, procedures, stats and monitor, the agent's model
%%% replaced by a fake OpenAI-compatible server that counts its calls.
-module(eagent_monitor_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2]).   %% cowboy handler: the fake model

-define(L, eagent_monitor_test_llm).
-define(CALLS, eagent_monitor_test_calls).
-define(PUMP, #{<<"id">> => <<"pump-m">>, <<"name">> => <<"Pump M">>, <<"tools">> => [<<"device_metrics">>],
                <<"metrics">> => [#{<<"name">> => <<"pressure_bar">>, <<"unit">> => <<"bar">>,
                                    <<"min">> => 0, <<"max">> => 6}],
                <<"monitor">> => #{<<"cooldown_minutes">> => 0,
                                   <<"checks">> => [<<"Is the outlet valve open?">>]}}).

%% -- pure -----------------------------------------------------------------------

metric_state_test() ->
    M = #{<<"name">> => <<"p">>, <<"min">> => 0, <<"max">> => 6},
    ?assertMatch(#{state := ok, value := 4}, eagent_monitor:metric_state(M, {ok, #{last => 4, min => 3, max => 5, mean => 4, count => 3}})),
    ?assertMatch(#{state := abnormal, value := 7.5}, eagent_monitor:metric_state(M, {ok, #{last => 7.5}})),
    ?assertMatch(#{state := abnormal}, eagent_monitor:metric_state(M, {ok, #{last => -1}})),
    ?assertMatch(#{state := no_data}, eagent_monitor:metric_state(M, {error, no_data})),
    %% a burst over before the check: the last value is normal again, the window was not
    Burst = {ok, #{last => 0, min => 0, max => 25, mean => 3, count => 10}},
    ?assertMatch(#{state := ok, value := 0}, eagent_monitor:metric_state(M, Burst, last)),
    ?assertMatch(#{state := abnormal, value := 25, judge := window}, eagent_monitor:metric_state(M, Burst, window)),
    ?assertMatch(#{state := abnormal, value := -1},
                 eagent_monitor:metric_state(M, {ok, #{last => 4, min => -1, max => 4, mean => 2, count => 3}}, window)),
    ?assertMatch(#{state := ok, value := 4},
                 eagent_monitor:metric_state(M, {ok, #{last => 4, min => 3, max => 5, mean => 4, count => 3}}, window)),
    ?assertMatch(#{state := no_data}, eagent_monitor:metric_state(M, {error, no_data}, window)),
    %% the default is last; a profile may ask for window
    #{judge := last} = eagent_monitor:settings(#{}),
    #{judge := window} = eagent_monitor:settings(#{<<"monitor">> => #{<<"judge">> => <<"window">>}}).

transitions_test() ->
    Open = [#{id => <<"a1">>, instance => <<"x">>, key => <<"metric:p">>}],
    ?assertEqual({[], [<<"a1">>]}, eagent_monitor:transitions(<<"x">>, [#{key => <<"metric:p">>, state => ok}], Open)),
    ?assertEqual({[], []}, eagent_monitor:transitions(<<"x">>, [#{key => <<"metric:p">>, state => abnormal}], Open)),
    ?assertEqual({[], []}, eagent_monitor:transitions(<<"x">>, [#{key => <<"metric:p">>, state => no_data}], Open)),
    New = #{key => <<"metric:t">>, state => abnormal},
    ?assertEqual({[New], []}, eagent_monitor:transitions(<<"x">>, [New], Open)),
    %% another instance's open alert does not count
    ?assertEqual({[#{key => <<"metric:p">>, state => abnormal}], []},
                 eagent_monitor:transitions(<<"y">>, [#{key => <<"metric:p">>, state => abnormal}], Open)).

settings_test() ->
    ?assertMatch(#{enabled := true, every_ms := 300_000, window_ms := 600_000, analyze := true},
                 eagent_monitor:settings(#{<<"metrics">> => [#{<<"name">> => <<"p">>, <<"max">> => 1}]})),
    ?assertMatch(#{enabled := false}, eagent_monitor:settings(#{<<"metrics">> => [#{<<"name">> => <<"p">>}]})),
    ?assertMatch(#{enabled := true, checks := [<<"c">>]},
                 eagent_monitor:settings(#{<<"monitor">> => #{<<"checks">> => [<<"c">>]}})).

%% -- a monitored pump -------------------------------------------------------

monitor_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [{timeout, 30, fun normal_opens_nothing/0},
                {timeout, 30, fun abnormal_opens_alert_with_analysis/0},
                {timeout, 30, fun normal_again_resolves/0},
                {timeout, 60, fun template_analysis_per_metric/0},
                %% Antodon: no model configured at all (antodon_model)
                {timeout, 30, fun no_model_prepared_analysis/0},
                fun invalid_monitor_settings/0,
                {timeout, 30, fun open_index_and_saves/0},
                fun findings_and_verdicts/0] end}.

setup() ->
    %% Antodon's model policy, as config/sys.config sets it (models:endpoint/2)
    application:set_env(models, endpoint_policy, {antodon_model, endpoint}),
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/monitor_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"},
                                                          {"AGENTS_METRICS_DIR", "metrics"},
                                                          {"AGENTS_PROCEDURES_DIR", "procedures"},
                                                          {"AGENTS_STATS_DIR", "stats"}]],
    %% these tests run checks with check_now/1: no scheduled check in between
    application:set_env(agents, monitor_spread_ms, 3_600_000),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    ets:new(?CALLS, [named_table, public]), ets:insert(?CALLS, {n, 0}),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', [{"/v1/chat/completions", ?MODULE, []}]}])}}),
    os:putenv("VLLM_BASE_URL", "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ "/v1"),
    os:putenv("LLM_MODEL", "local-test"),
    {ok, _} = application:ensure_all_started(models),
    %% (Antodon: no model selection, the model_select app: its policy decides)
    Pids = [start(M) || M <- [agent_tools, agent_registry, agent_supervisor, device_metrics,
                              procedure_store, eagent_stats, device_profiles,
                              eagent_monitor]],
    {ok, _} = device_profiles:put_profile(?PUMP),
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    application:unset_env(models, endpoint_policy),     %% set by setup: not for the tests after
    catch gen_server:stop(eagent_monitor),          %% open_index_and_saves starts a new one
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    application:stop(models),
    cowboy:stop_listener(?L),
    ets:delete(?CALLS),
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_METRICS_DIR", "AGENTS_PROCEDURES_DIR",
                             "AGENTS_STATS_DIR", "VLLM_BASE_URL", "LLM_MODEL"]],
    application:unset_env(agents, monitor_spread_ms),
    file:del_dir_r(Dir).

normal_opens_nothing() ->
    {ok, _} = device_metrics:record(<<"pump-m">>, #{<<"pressure_bar">> => 4.2}, undefined),
    {ok, Results} = eagent_monitor:check_now(<<"pump-m">>),
    ?assertMatch([#{kind := metric, state := ok, value := 4.2},
                  #{kind := check, state := not_learned}], Results),
    ?assertEqual([], eagent_monitor:alerts(#{})),
    %% the routine check was not learned: the model is asked it once, so it can be
    wait(fun() -> calls() =:= 1 andalso procedure_store:list(<<"pump-m">>) =/= [] end, 100),
    ?assertMatch([#{<<"example">> := <<"Is the outlet valve open?">>, <<"status">> := <<"progenitor">>}],
                 procedure_store:list(<<"pump-m">>)),
    %% not again within the hour
    {ok, _} = eagent_monitor:check_now(<<"pump-m">>),
    timer:sleep(200),
    ?assertEqual(1, calls()),
    ets:insert(?CALLS, {n, 0}).

abnormal_opens_alert_with_analysis() ->
    {ok, _} = device_metrics:record(<<"pump-m">>, #{<<"pressure_bar">> => 7.5}, undefined),
    {ok, _} = eagent_monitor:check_now(<<"pump-m">>),
    [A] = eagent_monitor:alerts(#{instance => <<"pump-m">>}),
    ?assertMatch(#{status := <<"open">>, metric := <<"pressure_bar">>, value := 7.5, max := 6}, A),
    wait(fun() -> maps:get(analysis_status, alert(maps:get(id, A))) =:= <<"done">> end, 100),
    ?assertMatch(#{analysis := <<"Close the bypass valve.">>}, alert(maps:get(id, A))),
    %% a monitoring analysis is a one-off: it teaches no procedure
    ?assertEqual([<<"Is the outlet valve open?">>], [E || #{<<"example">> := E} <- procedure_store:list(<<"pump-m">>)]),
    ?assertEqual(1, calls()),
    [Prompt] = prompts(),
    ?assertNotEqual(nomatch, binary:match(Prompt, <<"pressure_bar is 7.5 bar, outside its normal range (0 to 6 bar)">>)),
    %% still abnormal: no second alert, no second analysis
    {ok, _} = eagent_monitor:check_now(<<"pump-m">>),
    ?assertEqual(1, length(eagent_monitor:alerts(#{}))),
    ?assertEqual(1, calls()),
    {ok, #{status := <<"acknowledged">>, acked_by := <<"owner">>}} = eagent_monitor:ack(maps:get(id, A), <<"owner">>),
    %% the analysis ran as a monitor run through the model (and the check's lesson before it)
    _ = sys:get_state(eagent_stats),
    #{totals := #{deep := 2}} = eagent_stats:summary(#{window_ms => 3_600_000, instance => <<"pump-m">>}).

normal_again_resolves() ->
    {ok, _} = device_metrics:record(<<"pump-m">>, #{<<"pressure_bar">> => 4.0}, undefined),
    {ok, _} = eagent_monitor:check_now(<<"pump-m">>),
    ?assertEqual([], eagent_monitor:alerts(#{})),
    [R] = eagent_monitor:alerts(#{status => all}),
    ?assertMatch(#{status := <<"resolved">>, resolved_at := _}, R),
    #{<<"pump-m">> := #{results := [_, _]}} = eagent_monitor:status(all).

%% The model cannot be asked and the product takes the template path
%% (template_on_model_failure): the alert's analysis is the abnormal metric's
%% prepared explanation, not the analysis request's generic one.
template_analysis_per_metric() ->
    application:set_env(agents, template_on_model_failure, true),
    os:putenv("VLLM_BASE_URL", "http://127.0.0.1:9/v1"),       %% nothing listens there
    {ok, _} = device_profiles:start_agent(<<"pump-m">>, #{restart => true}),
    try
        {ok, _} = device_metrics:record(<<"pump-m">>, #{<<"pressure_bar">> => 7.9}, undefined),
        {ok, _} = eagent_monitor:check_now(<<"pump-m">>),
        [A] = eagent_monitor:alerts(#{instance => <<"pump-m">>}),
        wait(fun() -> maps:get(analysis_status, alert(maps:get(id, A))) =/= <<"running">> end, 400),
        #{analysis := Text, analysis_source := template} = alert(maps:get(id, A)),
        ?assertMatch(<<"Pump M: pressure_bar is 7.9 bar, outside its normal range (0 to 6).", _/binary>>, Text)
    after
        application:unset_env(agents, template_on_model_failure),
        os:putenv("VLLM_BASE_URL", "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ "/v1"),
        {ok, _} = device_profiles:start_agent(<<"pump-m">>, #{restart => true}),
        {ok, _} = device_metrics:record(<<"pump-m">>, #{<<"pressure_bar">> => 4.0}, undefined),
        {ok, _} = eagent_monitor:check_now(<<"pump-m">>)
    end.

%% Without a model the alert still gets an analysis: its prepared
%% explanation, and nothing is sent anywhere.
no_model_prepared_analysis() ->
    [os:unsetenv(V) || V <- ["VLLM_BASE_URL", "LLM_MODEL"]],
    N = calls(),
    try
        {ok, _} = device_metrics:record(<<"pump-m">>, #{<<"pressure_bar">> => 7.9}, undefined),
        {ok, _} = eagent_monitor:check_now(<<"pump-m">>),
        [A] = eagent_monitor:alerts(#{instance => <<"pump-m">>}),
        wait(fun() -> maps:get(analysis_status, alert(maps:get(id, A))) =:= <<"done">> end, 100),
        #{analysis := Text, analysis_source := template} = alert(maps:get(id, A)),
        ?assertMatch(<<"Pump M: pressure_bar is 7.9 bar, outside its normal range (0 to 6).", _/binary>>, Text),
        ?assertNotEqual(nomatch, binary:match(Text, <<"no model is configured">>)),
        ?assertEqual(N, calls())
    after
        os:putenv("VLLM_BASE_URL", "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ "/v1"),
        os:putenv("LLM_MODEL", "local-test"),
        {ok, _} = device_metrics:record(<<"pump-m">>, #{<<"pressure_bar">> => 4.0}, undefined),
        {ok, _} = eagent_monitor:check_now(<<"pump-m">>)
    end.

invalid_monitor_settings() ->
    Bad = fun(M) -> {error, {invalid, F, _}} = device_profiles:validate(maps:put(<<"monitor">>, M, ?PUMP)), F end,
    ?assertEqual(<<"monitor.every_minutes">>, Bad(#{<<"every_minutes">> => 0})),
    ?assertEqual(<<"monitor.judge">>, Bad(#{<<"judge">> => <<"max">>})),
    {ok, #{<<"monitor">> := #{<<"judge">> := <<"window">>}}} =
        device_profiles:validate(maps:put(<<"monitor">>, #{<<"judge">> => <<"window">>}, ?PUMP)),
    ?assertEqual(<<"monitor.checks">>, Bad(#{<<"checks">> => [<<>>]})),
    ?assertEqual(<<"monitor.analyze">>, Bad(#{<<"analyze">> => <<"yes">>})),
    ?assertEqual(<<"monitor">>, Bad(<<"on">>)).

%% -- the schedule: checks run by themselves, spread, nothing scanned ---------------

-define(SENSOR(Id), #{<<"id">> => Id, <<"name">> => Id, <<"tools">> => [<<"device_metrics">>],
                      <<"metrics">> => [#{<<"name">> => <<"t">>, <<"max">> => 10}],
                      <<"monitor">> => #{<<"every_minutes">> => 1, <<"analyze">> => false}}).

schedule_test_() ->
    {setup, fun setup_schedule/0, fun cleanup/1,
     fun(_) -> [{timeout, 30, fun scheduled_checks/0}] end}.

setup_schedule() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/schedule_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"},
                                                          {"AGENTS_METRICS_DIR", "metrics"},
                                                          {"AGENTS_STATS_DIR", "stats"}]],
    application:set_env(agents, monitor_spread_ms, 300),
    {ok, _} = profile_before_start(Dir),
    {ok, _} = application:ensure_all_started(cowboy),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([])}}),
    ets:new(?CALLS, [named_table, public]),
    {ok, _} = application:ensure_all_started(models),
    Pids = [start(M) || M <- [agent_tools, device_metrics, device_profiles, eagent_monitor]],
    {Dir, Pids}.

%% an instance that exists before the monitor starts is scheduled from the list
profile_before_start(Dir) ->
    F = filename:join([Dir, "profiles", "sensor-0.json"]),
    ok = filelib:ensure_dir(F),
    {file:write_file(F, jsx:encode(?SENSOR(<<"sensor-0">>))), F}.

scheduled_checks() ->
    Checked = fun(Id) -> maps:is_key(checked_at, maps:get(Id, eagent_monitor:status(Id), #{})) end,
    %% loaded at start, and added later (changed/1): both checked without check_now
    {ok, _} = device_profiles:put_profile(?SENSOR(<<"sensor-1">>)),
    {ok, _} = device_metrics:record(<<"sensor-1">>, #{<<"t">> => 5}, undefined),
    wait(fun() -> Checked(<<"sensor-0">>) andalso Checked(<<"sensor-1">>) end, 200),
    #{<<"sensor-1">> := #{checked_at := At, next_at := Next, results := [#{state := ok}]}} =
        eagent_monitor:status(<<"sensor-1">>),
    ?assertEqual(60_000, Next - At),
    %% the next check is on the schedule; a deleted instance leaves it
    #{next := Sched0} = sys:get_state(eagent_monitor),
    ?assertEqual(Next, maps:get(<<"sensor-1">>, Sched0)),
    ok = device_profiles:delete_profile(<<"sensor-1">>),
    #{next := Sched1} = sys:get_state(eagent_monitor),
    ?assertNot(maps:is_key(<<"sensor-1">>, Sched1)),
    ?assert(maps:is_key(<<"sensor-0">>, Sched1)).

%% An instance's open alerts come from the index: raised, cleared, and after a
%% restart of the monitor; opened alerts reach the disk within about a second.
open_index_and_saves() ->
    I = <<"pump-idx">>,
    Mine = fun() -> lists:sort([K || #{key := K} <- eagent_monitor:alerts(#{instance => I})]) end,
    {ok, #{id := A1}} = eagent_monitor:raise(I, <<"k1">>, #{kind => check}),
    {ok, #{id := A1}} = eagent_monitor:raise(I, <<"k1">>, #{kind => check}),   %% the same, not a second
    {ok, _} = eagent_monitor:raise(I, <<"k2">>, #{kind => check}),
    ?assertEqual([<<"k1">>, <<"k2">>], Mine()),
    ok = eagent_monitor:clear(I, <<"k1">>),
    ?assertEqual([<<"k2">>], Mine()),
    ?assertEqual(<<"resolved">>, maps:get(status, alert(A1))),
    File = filename:join(os:getenv("AGENTS_STATS_DIR"), "eagent_alerts.ets"),
    wait(fun() -> filelib:last_modified(File) =/= 0 andalso
                  element(2, lists:keyfind(size, 1, element(2, ets:tabfile_info(File)))) >= 2 end, 60),
    {ok, Info} = ets:tabfile_info(File),
    ?assert(proplists:get_value(size, Info) >= 2),
    %% a new monitor rebuilds the index from the saved alerts
    start(eagent_monitor),
    ?assertEqual([<<"k2">>], Mine()),
    ok = eagent_monitor:clear(I, <<"k2">>),
    ?assertEqual([], Mine()).

%% A finding raised again is one more occurrence of the open alert; a
%% person's verdict keeps it (true_positive) or resolves it, and says so in an
%% event.
findings_and_verdicts() ->
    I = <<"pump-f">>,
    F = #{kind => finding, title => <<"Pressure tampering">>, severity_id => 3, confidence => 80,
          evidence => [<<"e1">>], data => #{<<"source">> => <<"inspection">>}},
    {ok, #{id := Id, occurrences := 1, data := #{<<"source">> := <<"inspection">>}}} =
        eagent_monitor:raise(I, <<"f:tamper">>, F),
    {ok, #{id := Id, occurrences := 2, severity_id := 4, evidence := [<<"e2">>, <<"e1">>]}} =
        eagent_monitor:raise(I, <<"f:tamper">>, F#{severity_id => 4, evidence => [<<"e2">>]}),
    %% other kinds stay one alert, unchanged
    {ok, #{id := C1}} = eagent_monitor:raise(I, <<"c">>, #{kind => check}),
    {ok, #{id := C1} = C} = eagent_monitor:raise(I, <<"c">>, #{kind => check}),
    ?assertNot(maps:is_key(occurrences, C)),
    %% true_positive: still open, with who and why
    {ok, #{status := <<"open">>, verdict := <<"true_positive">>, verdict_by := <<"anna">>}} =
        eagent_monitor:verdict(Id, true_positive, <<"anna">>, <<"seen on site">>),
    %% false_positive: resolved
    {ok, #{status := <<"resolved">>, verdict := <<"false_positive">>}} =
        eagent_monitor:verdict(Id, false_positive, <<"anna">>, null),
    ?assertEqual({error, not_found}, eagent_monitor:verdict(<<"alert_none">>, benign, null, null)),
    ok = eagent_monitor:clear(I, <<"c">>).

%% -- helpers -------------------------------------------------------------------

alert(Id) ->
    [A] = [X || #{id := I} = X <- eagent_monitor:alerts(#{status => all}), I =:= Id],
    A.

calls() -> [{n, N}] = ets:lookup(?CALLS, n), N.
prompts() -> [P || {prompt, _, P} <- lists:keysort(2, ets:tab2list(?CALLS))].

wait(_, 0) -> ok;
wait(F, N) -> case F() of true -> ok; false -> receive after 30 -> wait(F, N - 1) end end.

start(M) ->
    case whereis(M) of undefined -> ok; Old -> catch gen_server:stop(Old) end,
    {ok, Pid} = case M of
        agent_tools -> agent_tools:start_link(#{});
        agent_registry -> agent_registry:start_link(#{});
        _ -> M:start_link()
    end,
    unlink(Pid),
    Pid.

init(Req0, State) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    #{<<"messages">> := Ms} = jsx:decode(Body, [return_maps]),
    ets:update_counter(?CALLS, n, 1),
    ets:insert(?CALLS, {prompt, erlang:unique_integer([monotonic]), maps:get(<<"content">>, lists:last(Ms))}),
    Resp = #{<<"choices">> => [#{<<"index">> => 0, <<"finish_reason">> => <<"stop">>,
                                 <<"message">> => #{<<"role">> => <<"assistant">>,
                                                    <<"content">> => <<"Close the bypass valve.">>}}]},
    {ok, cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Resp), Req1), State}.
