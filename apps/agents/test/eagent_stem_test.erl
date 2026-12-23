%%% eagent_stem_test.erl — STEM's parts in a real request: the 8 phases'
%%% events, the status tracker kept from them, the paths that used to leave
%%% it "running" (a failed model call, a monitor check with nothing to
%%% replay), what is never learned (evaluation runs, the fallback model), a
%%% truthful hand-over when only the window's peak was abnormal, and the
%%% tools' circuit breaker, which never opened until 2026-11-27.
-module(eagent_stem_test).
-include_lib("eunit/include/eunit.hrl").

-define(ID, <<"pump-stem">>).
-define(AGENT, <<"profile-pump-stem">>).
-define(PUMP, #{<<"id">> => ?ID, <<"name">> => <<"Pump for STEM">>,
                <<"metrics">> => [#{<<"name">> => <<"pressure_bar">>, <<"unit">> => <<"bar">>,
                                    <<"min">> => 0, <<"max">> => 6}]}).
-define(ASK, <<"What is the pressure now?">>).
-define(PHASES, [perceive, adapt, skill_match, reason, plan, execute, learn, respond]).

stem_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [
        {"every phase reports start and end, in order, then the response", fun phase_events/0},
        {"the tracker keeps the request's phases, its own duration and totals", fun tracker_status/0},
        {"a failed model call is answered from the template, not left running", fun model_error/0},
        {"a monitor check with nothing to replay ends without the model", fun monitor_skipped/0},
        {"an evaluation run teaches nothing and is not counted", fun golden_not_learned/0},
        {"an answer by the fallback model is not learned", fun fallback_not_learned/0},
        {"a past peak is handed over as a peak, with the current value", fun window_peak_note/0},
        {"a tool whose service is down is refused after 3 outages", fun breaker_opens/0},
        {"a tool's bad-argument errors never open its breaker", fun breaker_ignores_argument_errors/0},
        {"an open breaker refuses only its own tool, and probes again", {timeout, 30, fun breaker_per_tool/0}}
     ] end}.

setup() ->
    Dir = filename:join(scratch(), "eagent_stem_test_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_VECTORDB_DIR", "vectordb"},
                                                          {"AGENTS_PROFILES_DIR", "profiles"},
                                                          {"AGENTS_METRICS_DIR", "metrics"},
                                                          {"AGENTS_PROCEDURES_DIR", "procedures"},
                                                          {"AGENTS_STATS_DIR", "stats"}]],
    ok = filelib:ensure_dir(filename:join([Dir, "vectordb", "x"])),
    application:load(vecstore),
    {ok, _} = application:ensure_all_started(vecstore),
    ok = fake_embeddings_server:start(),
    os:putenv("EMBEDDINGS_BASE_URL", fake_embeddings_server:base_url()),
    os:putenv("EMBEDDINGS_MODEL", "test-embed"),
    application:set_env(stem, circuit_breaker_threshold, 3),
    Pids = [start(M) || M <- [agent_tools, vector_knowledge_store, procedure_store, device_metrics,
                              device_profiles, eagent_stats, stem_status_tracker, stem_cb_sup]],
    {ok, _} = device_profiles:put_profile(?PUMP),
    {ok, _} = device_metrics:record(?ID, #{<<"pressure_bar">> => 4.2}, undefined),
    #{dir => Dir, pids => Pids}.

cleanup(#{dir := Dir, pids := Pids}) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    fake_embeddings_server:stop(),
    application:stop(vecstore),
    [os:unsetenv(V) || V <- ["AGENTS_VECTORDB_DIR", "AGENTS_PROFILES_DIR", "AGENTS_METRICS_DIR",
                             "AGENTS_PROCEDURES_DIR", "AGENTS_STATS_DIR", "EMBEDDINGS_BASE_URL", "EMBEDDINGS_MODEL"]],
    file:del_dir_r(Dir).

%% -- the pipeline and STEM's tracker ------------------------------------------------

phase_events() ->
    {ok, R} = run(?ASK, #{notify => self()}),
    ?assertMatch(#{path := deep}, R),
    Events = drain(),
    Expected = lists:append([[{phase_start, P}, {phase_done, P}] || P <- ?PHASES]) ++ [response],
    ?assertEqual(Expected, [case E of {T, #{phase := P}} -> {T, P}; {T, _} -> T end || E <- Events]),
    %% one task id for the whole request
    ?assertEqual(1, length(lists:usort([maps:get(task_id, D) || {_, D} <- Events]))).

tracker_status() ->
    timer:sleep(1200),                                       %% longer than a request takes here
    {ok, _} = run(?ASK, #{}),
    timer:sleep(100),                                        %% the tracker takes casts
    {ok, S} = stem_status_tracker:get_status(?AGENT),
    ?assertMatch(#{pipeline_state := <<"idle">>, current_phase := <<"done">>, last_error := null}, S),
    ?assert(maps:get(total_tasks, S) >= 2),
    %% the request's own duration, not the time since the agent was first seen
    ?assert(maps:get(last_task_duration_ms, S) < 1000),
    ?assertEqual(lists:sort([atom_to_binary(P) || P <- ?PHASES]), lists:sort(maps:keys(maps:get(phases, S)))),
    [?assertMatch(#{state := <<"done">>}, St) || St <- maps:values(maps:get(phases, S))],
    ?assertMatch([#{success := true} | _], stem_status_tracker:get_history(?AGENT, 5)).

%% Antodon: a failed model call is answered from the prepared template
%% (eagent returns the error); the run ends, and the tracker is not left
%% "running".
%% Antodon's setting (sys.config): a failed model call ends on the template path
model_error() ->
    application:set_env(agents, template_on_model_failure, true),
    try model_error1() after application:unset_env(agents, template_on_model_failure) end.

model_error1() ->
    {ok, R} = eagent_pipeline:run(?ID, <<"Why is the pressure what it is?">>,
                                  #{deep => fun(_) -> {error, model_down} end, notify => self(), mode => deep}),
    ?assertMatch(#{path := template, model_error := <<"model_down">>,
                   template := #{cause := model_failed}}, R),
    _ = drain(),
    timer:sleep(100),
    {ok, S} = stem_status_tracker:get_status(?AGENT),
    ?assertNotEqual(<<"running">>, maps:get(pipeline_state, S)),
    %% the next request starts clean
    {ok, _} = run(?ASK, #{}),
    timer:sleep(100),
    ?assertMatch({ok, #{pipeline_state := <<"idle">>, last_error := null}}, stem_status_tracker:get_status(?AGENT)).

monitor_skipped() ->
    {ok, R} = eagent_pipeline:run(?ID, <<"Is the flow steady over the night shift?">>,
                                  #{deep => fun(_) -> error(the_model_must_not_be_asked) end,
                                    mode => monitor, notify => self()}),
    ?assertMatch(#{path := skipped, reply := null}, R),
    ?assertMatch([{response, #{skipped := true}} | _], lists:reverse(drain())),
    timer:sleep(100),
    ?assertMatch({ok, #{pipeline_state := <<"idle">>}}, stem_status_tracker:get_status(?AGENT)).

golden_not_learned() ->
    Before = procedure_store:list(?ID),
    Runs = length(eagent_stats:recent_runs(#{instance => ?ID})),
    {ok, R} = eagent_pipeline:run(?ID, <<"What is the pressure right now, in bar?">>,
                                  #{deep => fun stub_model/1, requester => <<"golden">>, mode => deep}),
    ?assertMatch(#{path := deep, learned := #{skipped := <<"golden_run">>}}, R),
    ?assertEqual(Before, procedure_store:list(?ID)),
    ?assertEqual(Runs, length(eagent_stats:recent_runs(#{instance => ?ID}))).

fallback_not_learned() ->
    Before = procedure_store:list(?ID),
    Deep = fun(M) -> put(eagent_model_fallback, <<"qwen2.5-3b-instruct">>), stub_model(M) end,
    {ok, R} = eagent_pipeline:run(?ID, <<"What is the pressure at the pump outlet?">>, #{deep => Deep, mode => deep}),
    ?assertMatch(#{learned := #{skipped := <<"fallback_model">>}, model_fallback := <<"qwen2.5-3b-instruct">>}, R),
    ?assertEqual(Before, procedure_store:list(?ID)).

window_peak_note() ->
    [#{<<"id">> := Id} | _] = [P || #{<<"example">> := ?ASK} = P <- procedure_store:list(?ID)],
    {ok, _} = fast_path:set_status(Id, <<"committed">>),
    {ok, Fast} = run(?ASK, #{}),
    ?assertMatch(#{path := fast}, Fast),
    %% a spike, then back to normal: the window's highest is out of range, the current value is not
    {ok, _} = device_metrics:record(?ID, #{<<"pressure_bar">> => 7.5}, undefined),
    timer:sleep(5),
    {ok, _} = device_metrics:record(?ID, #{<<"pressure_bar">> => 4.2}, undefined),
    Self = self(),
    Deep = fun(M) -> Self ! {to_model, M}, stub_model(M) end,
    {ok, R} = eagent_pipeline:run(?ID, ?ASK, #{deep => Deep}),
    ?assertMatch(#{path := deep}, R),
    ?assertNotEqual(nomatch, binary:match(maps:get(escalated, R), <<"now">>)),
    receive {to_model, M} ->
        ?assertNotEqual(nomatch, binary:match(M, <<"pressure_bar reached 7.5 bar in the window it read (it is 4.2 bar now)">>)),
        ?assertEqual(nomatch, binary:match(M, <<"pressure_bar = 7.5">>))
    after 1000 -> error(no_hand_over)
    end.

%% -- the tools' circuit breaker -----------------------------------------------------

breaker_opens() ->
    Calls = counter(),
    tool(<<"flaky_api">>, fun(_, _) -> bump(Calls), {error, {failed_connect, [{inet, [inet], econnrefused}]}} end),
    [?assertMatch({error, {failed_connect, _}}, agent_tools:execute_tool(<<"flaky_api">>, #{})) || _ <- [1, 2, 3]],
    ?assertMatch({error, {circuit_breaker_open, _}}, agent_tools:execute_tool(<<"flaky_api">>, #{})),
    ?assertEqual(3, count(Calls)),                 %% the 4th call never reached the service
    {error, {circuit_breaker_open, Why}} = agent_tools:execute_tool(<<"flaky_api">>, #{}),
    ?assertNotEqual(nomatch, binary:match(Why, <<"flaky_api is unavailable right now">>)).

breaker_ignores_argument_errors() ->
    tool(<<"strict_calc">>, fun(_, _) -> {error, {invalid_argument, <<"expression">>}} end),
    [?assertMatch({error, {invalid_argument, _}}, agent_tools:execute_tool(<<"strict_calc">>, #{})) || _ <- lists:seq(1, 6)],
    ?assertEqual(false, agent_tools:outage({invalid_argument, <<"expression">>})),
    ?assert(agent_tools:outage(timeout)),
    ?assert(agent_tools:outage(<<"formal_check: the checker answered HTTP 503">>)).

breaker_per_tool() ->
    %% flaky_api is open (breaker_opens); another tool runs as usual
    tool(<<"steady_api">>, fun(_, _) -> {ok, <<"fine">>} end),
    ?assertMatch({error, {circuit_breaker_open, _}}, agent_tools:execute_tool(<<"flaky_api">>, #{})),
    ?assertEqual({ok, <<"fine">>}, agent_tools:execute_tool(<<"steady_api">>, #{})),
    %% after the open period the breaker lets one call through: the service is back
    tool(<<"flaky_api">>, fun(_, _) -> {ok, <<"back">>} end),
    timer:sleep(10_200),
    ?assertEqual({ok, <<"back">>}, agent_tools:execute_tool(<<"flaky_api">>, #{})),
    ?assertMatch(#{state := closed}, stem_circuit_breaker:status(tool_flaky_api)).

%% -- helpers ------------------------------------------------------------------------

run(Msg, Opts) ->
    eagent_pipeline:run(?ID, Msg, Opts#{deep => fun stub_model/1}).

%% Stands in for the agent: reads the pressure summary, as a model would.
stub_model(_Msg) ->
    Args = #{<<"operation">> => <<"summary">>, <<"device">> => ?ID, <<"metric">> => <<"pressure_bar">>},
    Result = agent_tools:execute_tool(device_metrics, Args),
    {ok, <<"The pressure is normal.">>, [#{tool => <<"device_metrics">>, args => Args, result => Result}], undefined}.

tool(Name, Fun) ->
    ok = agent_tools:register_tool(Name, #{<<"name">> => Name, <<"description">> => <<"test">>,
                                           <<"parameters">> => #{<<"type">> => <<"object">>}}),
    ok = agent_tools:register_executor(Name, Fun, #{}).

counter() -> counters:new(1, []).
bump(C) -> counters:add(C, 1, 1).
count(C) -> counters:get(C, 1).

drain() -> drain([]).
drain(Acc) ->
    receive {pipeline_event, T, D} -> drain([{T, D} | Acc])
    after 50 -> lists:reverse(Acc)
    end.

start(M) ->
    case whereis(M) of
        undefined -> ok;
        Old -> catch gen_server:stop(Old)
    end,
    {ok, Pid} = case M of
        agent_tools -> agent_tools:start_link(#{});
        _ -> M:start_link()
    end,
    unlink(Pid),
    Pid.

scratch() ->
    {ok, Cwd} = file:get_cwd(),
    filename:join(Cwd, "_build/test").
