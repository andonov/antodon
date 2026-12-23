%%% eagent_pipeline_test.erl — the 8-phase pipeline and its fast path
%%%
%%% Real procedure_store, device_profiles, device_metrics and vecstore
%%% (temp dirs), the fake embeddings server, and a stub in place of the
%%% model that counts how often it is asked.
-module(eagent_pipeline_test).
-include_lib("eunit/include/eunit.hrl").

-define(PUMP, #{<<"id">> => <<"pump-x200">>, <<"name">> => <<"X200 dosing pump">>,
                <<"metrics">> => [#{<<"name">> => <<"pressure_bar">>, <<"unit">> => <<"bar">>,
                                    <<"min">> => 0, <<"max">> => 6}]}).
-define(ASK, <<"What is the pressure now?">>).
-define(DEEP_CALLS, eagent_pipeline_test_deep_calls).

%% -- pure helpers --------------------------------------------------------------

normalise_test() ->
    ?assertEqual(<<"what is the pressure now">>, fast_path:normalise(<<"  What is the PRESSURE, now?? ">>)),
    ?assertEqual(<<"set to 5.5 bar">>, fast_path:normalise(<<"Set to 5.5 bar.">>)),
    ?assertEqual(<<"налягане на помпа 3"/utf8>>, fast_path:normalise(<<"Налягане на Помпа 3!"/utf8>>)).

numbers_test() ->
    ?assertEqual([], fast_path:numbers(<<"pressure now?">>)),
    ?assertEqual([<<"5.5">>, <<"7">>], fast_path:numbers(<<"set 7 to 5,5">>)).

mentioned_metrics_test() ->
    P = #{<<"metrics">> => [#{<<"name">> => <<"pressure_bar">>}, #{<<"name">> => <<"temp_c">>},
                            #{<<"name">> => <<"pt_101">>}, #{<<"name">> => <<"level_pct">>}]},
    ?assertEqual([<<"pressure_bar">>], fast_path:mentioned_metrics(<<"What is the pressure now?">>, P)),
    ?assertEqual([<<"level_pct">>, <<"temp_c">>], fast_path:mentioned_metrics(<<"Tank level and temperature?">>, P)),
    ?assertEqual([<<"pt_101">>], fast_path:mentioned_metrics(<<"PT-101 reading">>, P)),
    ?assertEqual([], fast_path:mentioned_metrics(<<"How is it going?">>, P)).

states_values_test() ->
    M = [{<<"pressure_bar">>, <<"bar">>}, {<<"temp">>, <<"°C"/utf8>>}],
    ?assert(fast_path:states_values(<<"PRESSURE_BAR = 4.2">>, M)),
    ?assert(fast_path:states_values(<<"It is at 4,2 bar now.">>, M)),
    ?assert(fast_path:states_values(<<"Temperature 21 °C"/utf8>>, M)),
    ?assertNot(fast_path:states_values(<<"The barrel holds chlorine.">>, M)),
    ?assertNot(fast_path:states_values(<<"Up to 6 bars of chocolate.">>, [{<<"x">>, <<"bar">>}])),
    ?assertNot(fast_path:states_values(<<"anything">>, [])).

classify_test() ->
    Read = #{tool => <<"device_metrics">>, args => #{<<"operation">> => <<"summary">>}, result => {ok, <<"{}">>}},
    Kb   = #{tool => <<"knowledge_base_retrieval">>, args => #{}, result => {ok, <<"{}">>}},
    ?assertEqual({answer, []}, fast_path:classify([])),
    ?assertEqual({answer, []}, fast_path:classify([Kb])),
    ?assertEqual({steps, [#{<<"tool">> => <<"device_metrics">>, <<"args">> => #{<<"operation">> => <<"summary">>}}]},
                 fast_path:classify([Kb, Read, Read])),
    ?assertMatch({skip, {failed_tools, _}}, fast_path:classify([Read#{result => {error, x}}])),
    %% a failed call the model corrected is left out; one it did not, blocks
    ?assertEqual(fast_path:classify([Read]), fast_path:classify([Read#{result => {error, x}}, Read])),
    ?assertMatch({skip, {failed_tools, _}}, fast_path:classify([Read, Read#{result => {error, x}}])),
    ?assertMatch({skip, {unsupported_tools, [<<"shell">>]}},
                 fast_path:classify([#{tool => <<"shell">>, args => #{}, result => {ok, <<>>}}])).

maturity_test() ->
    P = fun(S, Uses) -> #{<<"status">> => S, <<"uses">> => Uses} end,
    ?assertEqual(none, fast_path:maturity(P(<<"progenitor">>, 0), [pending, partial], [])),
    ?assertMatch({<<"committed">>, _}, fast_path:maturity(P(<<"progenitor">>, 0), [partial, success], [])),
    ?assertEqual(none, fast_path:maturity(P(<<"committed">>, 3), [], [success, pending])),
    ?assertMatch({<<"mature">>, _}, fast_path:maturity(P(<<"committed">>, 10), [], [success])),
    ?assertMatch({<<"retired">>, _}, fast_path:maturity(P(<<"committed">>, 10), [], [success, failure])),
    %% mature tolerates a failure, not a poor record
    ?assertEqual(none, fast_path:maturity(P(<<"mature">>, 30), [], [success, success, success, failure])),
    ?assertMatch({<<"retired">>, _}, fast_path:maturity(P(<<"mature">>, 30), [], [success, failure, failure])),
    ?assertEqual(none, fast_path:maturity(P(<<"retired">>, 30), [success], [success])),
    %% the answer it was learned from scored failure (a person marked it wrong,
    %% after the judge had found it right): retired at any stage, never replayed
    [?assertMatch({<<"retired">>, _}, fast_path:maturity(P(S, 3), [success, failure], [success]))
     || S <- [<<"progenitor">>, <<"committed">>, <<"mature">>]],
    ?assertMatch({<<"retired">>, _}, fast_path:maturity(P(<<"progenitor">>, 0), [failure], [])).

render_summary_test() ->
    Line = iolist_to_binary(fast_path:render_step(<<"device_metrics">>, #{},
             #{<<"metric">> => <<"pressure_bar">>, <<"last">> => 4.2, <<"min">> => 3.9,
               <<"mean">> => 4.1, <<"max">> => 4.4, <<"count">> => 12, <<"window_ms">> => 3_600_000})),
    ?assertEqual(<<"pressure_bar: 4.2 now; over the last 60 minutes: min 3.9, mean 4.1, max 4.4 (12 samples)">>, Line),
    %% the instance's metrics, as list_metrics gives them: each with its latest
    %% value (the model may answer "what are the values now" from this read; the
    %% replay printed the names only, and the operator got no values)
    ?assertEqual(<<"level_pct: 61 now\n- temp_c: 23 now\n- flow">>,
                 iolist_to_binary(fast_path:render_step(<<"device_metrics">>, #{},
                     #{<<"metrics">> => [#{<<"metric">> => <<"level_pct">>, <<"last_value">> => 61, <<"samples">> => 3},
                                         #{<<"metric">> => <<"temp_c">>, <<"last_value">> => 23, <<"samples">> => 3},
                                         #{<<"metric">> => <<"flow">>}]}))),
    %% the whole device's summary (summary without a metric): each metric's
    %% statistics, as in the live learning test's B2 (2026-11-29)
    ?assertEqual(<<"level_pct: 61 now; over the last 60 minutes: min 55, mean 58.0, max 61 (2 samples)\n- "
                   "temp_c: no samples in the window">>,
                 iolist_to_binary(fast_path:render_step(<<"device_metrics">>, #{},
                     #{<<"window_minutes">> => 60,
                       <<"metrics">> => [#{<<"metric">> => <<"level_pct">>, <<"last">> => 61, <<"min">> => 55,
                                           <<"mean">> => 58.0, <<"max">> => 61, <<"count">> => 2,
                                           <<"window_ms">> => 3_600_000},
                                         #{<<"metric">> => <<"temp_c">>, <<"no_data_in_window">> => true}]}))).

%% parameters: template, signature, slots
template_test() ->
    ?assertEqual(<<"pressure over the last # minutes">>, fast_path:template(<<"pressure over the last 30 minutes">>)),
    ?assertEqual(fast_path:template(<<"set 7 to 5.5">>), fast_path:template(<<"set 8 to 6">>)).

signature_test() ->
    S = fun(Args) -> [#{<<"tool">> => <<"device_metrics">>, <<"args">> => Args}] end,
    Base = #{<<"device">> => <<"p">>, <<"metric">> => <<"pressure_bar">>, <<"operation">> => <<"summary">>},
    %% the window is incidental, the metric is not
    ?assertEqual(fast_path:signature(S(Base)), fast_path:signature(S(Base#{<<"window_minutes">> => 10}))),
    ?assertNotEqual(fast_path:signature(S(Base)), fast_path:signature(S(Base#{<<"metric">> => <<"flow">>}))),
    Ask = fun(Q) -> [#{<<"tool">> => <<"ask_owner">>, <<"args">> => #{<<"owner">> => <<"v">>, <<"question">> => Q}}] end,
    ?assertEqual(fast_path:signature(Ask(<<"how open?">>)), fast_path:signature(Ask(<<"opening now?">>))).

slots_and_fill_test() ->
    Steps = [#{<<"tool">> => <<"device_metrics">>,
               <<"args">> => #{<<"metric">> => <<"pressure_bar">>, <<"operation">> => <<"summary">>,
                               <<"window_minutes">> => 30}}],
    Example = <<"Pressure of pump 2 over the last 30 minutes?">>,
    Slots = fast_path:slots(Example, Steps),
    ?assertEqual([#{<<"step">> => 1, <<"arg">> => <<"window_minutes">>, <<"number">> => 2}], Slots),
    Proc = #{<<"steps">> => Steps, <<"slots">> => Slots},
    {ok, #{<<"steps">> := [#{<<"args">> := #{<<"window_minutes">> := 60}}]}} =
        fast_path:fill(Proc, Example, <<"Pressure of pump 2 over the last 60 minutes?">>),
    %% "pump 2" is not a slot: another pump is another request
    ?assertEqual(none, fast_path:fill(Proc, Example, <<"Pressure of pump 3 over the last 60 minutes?">>)),
    ?assertEqual(none, fast_path:fill(Proc, Example, <<"Pressure over the last 60 minutes?">>)),
    ?assertEqual(none, fast_path:fill(Proc#{<<"slots">> => []}, Example, <<"Pressure of pump 2 over the last 60 minutes?">>)).

%% -- the pipeline --------------------------------------------------------------

pipeline_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [
        {"a new request goes to the model and teaches a procedure", fun first_request_is_deep/0},
        {"a progenitor procedure does not run without the model",   fun progenitor_stays_deep/0},
        {"an approved procedure answers without the model",          fun committed_runs_fast/0},
        {"a paraphrase matches by similarity",                        fun paraphrase_runs_fast/0},
        {"different numbers mean a different request",                fun numbers_guard/0},
        {"mode deep skips the fast path",                             fun mode_deep/0},
        {"an abnormal value escalates to the model",                  fun abnormal_escalates/0},
        {"without a model an abnormal replay is explained",           fun no_model_abnormal/0},
        {"procedure and profile explanations win over defaults",     fun explanation_sources/0},
        {"without a model nor procedure: what it can answer",         fun no_model_no_procedure/0},
        {"a failed model call is explained, the error kept",          fun model_failure_explained/0},
        {"writes need the model unless the profile allows them",     fun writes_need_model/0},
        {"fast path off for the instance",                            fun disabled_profile/0},
        {"another number in a slot replays with it",                  fun slot_replays/0},
        {"an answer claiming an action not taken is not learned",    fun no_learning_of_actions_not_taken/0},
        {"incidental argument changes merge into one procedure",     fun merges_by_signature/0},
        {"steps carrying the request's own text are not learned",    fun request_specific_skipped/0},
        {"an answer stating live values it did not read is not learned", fun live_values_skipped/0},
        {"a question about another metric never runs the procedure", fun other_metric_not_matched/0},
        {"duplicates are consolidated",                               fun consolidates/0},
        {"a team's model calls stop at its quota",                     fun model_quota/0},
        {"the model is told how to reason: the strategy adapt chose", fun strategy_reaches_agent/0}
     ] end}.

setup() ->
    Dir = filename:join(scratch(), "eagent_pipeline_test_" ++ integer_to_list(erlang:unique_integer([positive]))),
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
    os:putenv("AGENTS_CLIENT_LIMITS", "{\"quota-team\": {\"model_calls_per_hour\": 1}}"),
    persistent_term:erase({eagent_limits, config}),
    Pids = [start(M) || M <- [agent_tools, vector_knowledge_store, procedure_store,
                              device_metrics, device_profiles, eagent_stats, eagent_limits]],
    {ok, _} = device_profiles:put_profile(?PUMP),
    {ok, _} = device_metrics:record(<<"pump-x200">>, #{<<"pressure_bar">> => 4.2}, undefined),
    ets:new(?DEEP_CALLS, [named_table, public]),
    ets:insert(?DEEP_CALLS, {n, 0}),
    #{dir => Dir, pids => Pids}.

cleanup(#{dir := Dir, pids := Pids}) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    fake_embeddings_server:stop(),
    application:stop(vecstore),
    ets:delete(?DEEP_CALLS),
    [os:unsetenv(V) || V <- ["AGENTS_VECTORDB_DIR", "AGENTS_PROFILES_DIR", "AGENTS_METRICS_DIR",
                             "AGENTS_PROCEDURES_DIR", "AGENTS_STATS_DIR", "EMBEDDINGS_BASE_URL", "EMBEDDINGS_MODEL"]],
    file:del_dir_r(Dir).

first_request_is_deep() ->
    {ok, R} = run(?ASK, #{}),
    ?assertMatch(#{path := deep, procedure := null, learned := #{learned := _}}, R),
    ?assertEqual(1, deep_calls()),
    [Proc] = procedure_store:list(<<"pump-x200">>),
    ?assertMatch(#{<<"status">> := <<"progenitor">>, <<"kind">> := <<"steps">>, <<"example">> := ?ASK}, Proc),
    ?assertEqual([perceive, adapt, skill_match, reason, plan, execute, learn, respond],
                 [maps:get(phase, P) || P <- maps:get(phase_trace, R)]).

progenitor_stays_deep() ->
    {ok, R} = run(?ASK, #{}),
    ?assertMatch(#{path := deep, learned := #{merged := _}}, R),
    ?assertEqual(2, deep_calls()),
    ?assertEqual(1, length(procedure_store:list(<<"pump-x200">>))).

committed_runs_fast() ->
    [#{<<"id">> := Id}] = procedure_store:list(<<"pump-x200">>),
    {ok, _} = fast_path:set_status(Id, <<"committed">>),
    {ok, R} = run(?ASK, #{}),
    ?assertMatch(#{path := fast, procedure := Id, escalated := null}, R),
    ?assertEqual(2, deep_calls()),
    ?assertNotEqual(nomatch, binary:match(maps:get(reply, R), <<"pressure_bar: 4.2 now">>)),
    [Reason | _] = [D || #{phase := reason, data := D} <- maps:get(phase_trace, R)],
    ?assertMatch(#{model := false}, Reason),
    {ok, #{<<"uses">> := 1, <<"first_fast_at">> := _, <<"committed_at">> := _,
           <<"model_runs_to_commit">> := 2}} = procedure_store:get(Id),
    %% the dashboard's log has both kinds of run
    _ = sys:get_state(eagent_stats),
    #{totals := #{fast := 1, deep := 2}, learning := #{model_runs_to_trusted := #{p50 := 2}}} =
        eagent_stats:summary(#{window_ms => 3_600_000, instance => <<"pump-x200">>}),
    %% the latest run, with its phases, for the dashboard's "inside a request"
    [Latest | _] = eagent_stats:recent_runs(#{instance => <<"pump-x200">>}),
    ?assertMatch(#{path := fast, message := ?ASK, procedure := Id, id := _}, Latest),
    ?assertEqual([perceive, adapt, skill_match, reason, plan, execute, learn, respond],
                 [P || #{phase := P} <- maps:get(trace, Latest)]),
    ?assert(is_binary(iolist_to_binary(json:encode(Latest)))).

paraphrase_runs_fast() ->
    {ok, R} = run(<<"Pressure reading please">>, #{}),
    ?assertMatch(#{path := fast}, R),
    ?assertEqual(2, deep_calls()).

numbers_guard() ->
    {ok, R} = run(<<"What is the pressure in 5 minutes?">>, #{}),
    ?assertMatch(#{path := deep}, R),
    [Match] = [D || #{phase := skill_match, data := D} <- maps:get(phase_trace, R)],
    ?assertMatch(#{matched := false, why := <<"different_numbers">>}, Match).

mode_deep() ->
    N = deep_calls(),
    {ok, R} = run(?ASK, #{mode => deep}),
    ?assertMatch(#{path := deep}, R),
    ?assertEqual(N + 1, deep_calls()).

abnormal_escalates() ->
    {ok, _} = device_metrics:record(<<"pump-x200">>, #{<<"pressure_bar">> => 7.5}, undefined),
    N = deep_calls(),
    {ok, R} = run(?ASK, #{}),
    ?assertMatch(#{path := deep}, R),
    ?assertNotEqual(nomatch, binary:match(maps:get(escalated, R), <<"abnormal">>)),
    ?assertEqual(N + 1, deep_calls()),
    %% the model is told what the replay found, then gets the question
    [{last_message, ToModel}] = ets:lookup(?DEEP_CALLS, last_message),
    ?assertNotEqual(nomatch, binary:match(ToModel, <<"found pressure_bar = 7.5, outside its normal range 0 to 6 bar">>)),
    ?assertMatch({_, _}, binary:match(ToModel, ?ASK)),
    %% both the replay and the model's run are in the trace
    ?assertEqual(2, length([x || #{phase := execute} <- maps:get(phase_trace, R)])).

no_model_abnormal() ->
    N = deep_calls(),
    {ok, R} = run_no_model(?ASK),
    #{path := template, procedure := ProcId, escalated := Esc, reply := Reply,
      template := #{key := <<"abnormal">>, source := default, cause := no_model}} = R,
    ?assert(is_binary(ProcId)),
    ?assertNotEqual(nomatch, binary:match(Esc, <<"abnormal">>)),
    ?assertNotEqual(nomatch, binary:match(Reply, <<"pressure_bar is 7.5 bar, outside its normal range (0 to 6)">>)),
    %% what the replay read before it stopped
    ?assertNotEqual(nomatch, binary:match(Reply, <<"What the routine check read:\n- pressure_bar: 7.5 now">>)),
    ?assertNotEqual(nomatch, binary:match(Reply, <<"no model is configured">>)),
    ?assertEqual(N, deep_calls()),
    ?assertNot(maps:is_key(model_error, R)),
    %% the trace is in order: the last reason phase is the one that gave way
    Reason = lists:last([D || #{phase := reason, data := D} <- maps:get(phase_trace, R)]),
    ?assertMatch(#{model := false, no_model := _}, Reason),
    %% the dashboard counts it
    _ = sys:get_state(eagent_stats),
    #{totals := #{template := T}} = eagent_stats:summary(#{window_ms => 3_600_000, instance => <<"pump-x200">>}),
    ?assert(T >= 1).

explanation_sources() ->
    Custom = maps:put(<<"explanations">>,
                      #{<<"abnormal:pressure_bar">> => <<"Pump pressure {value}{unit} is too high. {missing}">>},
                      ?PUMP),
    {ok, _} = device_profiles:put_profile(Custom),
    try
        {ok, #{reply := R1, template := #{key := <<"abnormal:pressure_bar">>, source := profile}}} =
            run_no_model(?ASK),
        %% filled where known, left where not
        ?assertMatch(<<"Pump pressure 7.5 bar is too high. {missing}", _/binary>>, R1),
        [#{<<"id">> := Id}] = [P || #{<<"status">> := <<"committed">>} = P <- procedure_store:list(<<"pump-x200">>)],
        _ = procedure_store:update(Id, fun(P) ->
                P#{<<"explanations">> => #{<<"abnormal">> => <<"Seed text for {procedure}">>}} end),
        {ok, #{reply := R2, template := #{key := <<"abnormal">>, source := procedure}}} = run_no_model(?ASK),
        ?assertMatch(<<"Seed text for What is the pressure now?", _/binary>>, R2),
        _ = procedure_store:update(Id, fun(P) -> maps:remove(<<"explanations">>, P) end)
    after
        {ok, _} = device_profiles:put_profile(?PUMP)
    end.

no_model_no_procedure() ->
    {ok, R} = run_no_model(<<"Is the bypass valve open?">>),
    #{path := template, procedure := null, escalated := null, reply := Reply,
      template := #{key := <<"no_procedure">>, cause := no_model}} = R,
    ?assertNotEqual(nomatch, binary:match(Reply, <<"X200 dosing pump has no learned answer">>)),
    %% it offers what it can answer without a model
    ?assertNotEqual(nomatch, binary:match(Reply, <<"It can answer, for example:\n- ", ?ASK/binary>>)).

model_failure_explained() ->
    Failing = fun(_) -> {error, {model_call_failed, {request_failed, econnrefused}}} end,
    %% by default a failed call is an error, as before
    ?assertMatch({error, {model_call_failed, _}}, eagent_pipeline:run(<<"pump-x200">>, ?ASK, #{deep => Failing})),
    %% a product that asks for it gets the prepared explanation instead
    application:set_env(agents, template_on_model_failure, true),
    try model_failure_explained1(Failing) after application:unset_env(agents, template_on_model_failure) end.

model_failure_explained1(Failing) ->
    {ok, R} = eagent_pipeline:run(<<"pump-x200">>, ?ASK, #{deep => Failing}),
    #{path := template, model_error := Err, reply := Reply, template := #{cause := model_failed}} = R,
    ?assertNotEqual(nomatch, binary:match(Err, <<"econnrefused">>)),
    ?assertNotEqual(nomatch, binary:match(Reply, <<"the model could not be asked">>)),
    %% the trace is in order: the last reason phase is the one that gave way
    Reason = lists:last([D || #{phase := reason, data := D} <- maps:get(phase_trace, R)]),
    ?assertMatch(#{model := true, fallback := template}, Reason).

writes_need_model() ->
    Proc = #{<<"id">> => <<"proc_w">>, <<"instance">> => <<"pump-x200">>, <<"status">> => <<"committed">>,
             <<"example">> => <<"restart the pump">>, <<"kind">> => <<"steps">>,
             <<"steps">> => [#{<<"tool">> => <<"device_api">>,
                               <<"args">> => #{<<"path">> => <<"/restart">>, <<"method">> => <<"POST">>}}]},
    ?assertEqual({none, writes_need_the_model},
                 fast_path:select([{1.0, Proc}], ?PUMP, <<"restart the pump">>)),
    ?assertMatch({ok, 1.0, _},
                 fast_path:select([{1.0, Proc}], maps:put(<<"fast_path_writes">>, true, ?PUMP), <<"restart the pump">>)).

disabled_profile() ->
    {ok, _} = device_profiles:put_profile(maps:put(<<"fast_path">>, false, ?PUMP)),
    {ok, R} = run(<<"Pressure reading please">>, #{}),
    ?assertMatch(#{path := deep}, R),
    [Match] = [D || #{phase := skill_match, data := D} <- maps:get(phase_trace, R)],
    ?assertMatch(#{skipped := true}, Match),
    {ok, _} = device_profiles:put_profile(?PUMP).

%% an answer reporting a command this run did not send is not learned: an
%% approval id none of its tool results produced, or "pending approval" with no write
no_learning_of_actions_not_taken() ->
    Read = [#{<<"tool">> => <<"device_metrics">>,
              <<"args">> => #{<<"device">> => <<"pump-x200">>, <<"metric">> => <<"pressure_bar">>, <<"operation">> => <<"summary">>}}],
    ?assertEqual({skipped, claims_action_not_taken},
                 fast_path:learn(<<"pump-x200">>, <<"Restart the pump now">>,
                                 <<"Pressure is 4.2 bar. The restart is pending operator approval (approval_id: appr_c22c52fcee1b).">>,
                                 calls(Read), undefined)),
    ?assertEqual({skipped, claims_action_not_taken},
                 fast_path:learn(<<"pump-x200">>, <<"Restart the pump now">>,
                                 <<"Pressure is 4.2 bar; the restart is pending approval.">>, calls(Read), undefined)),
    %% the same claim, made by the run that sent the write, is its own: not skipped for it
    Write = Read ++ [#{<<"tool">> => <<"device_api">>,
                       <<"args">> => #{<<"device">> => <<"pump-x200">>, <<"path">> => <<"/restart">>, <<"method">> => <<"POST">>}}],
    ?assertNotEqual({skipped, claims_action_not_taken},
                    fast_path:learn(<<"pump-x200">>, <<"Restart the pump now">>,
                                    <<"The restart is pending operator approval.">>, calls(Write), undefined)).

slot_replays() ->
    %% a metric without a range (abnormal_escalates left pressure out of range)
    {ok, _} = device_metrics:record(<<"pump-x200">>, #{<<"temperature_c">> => 21}, undefined),
    Ex = <<"Temperature over the last 30 minutes?">>,
    Steps = [#{<<"tool">> => <<"device_metrics">>,
               <<"args">> => #{<<"device">> => <<"pump-x200">>, <<"metric">> => <<"temperature_c">>,
                               <<"operation">> => <<"summary">>, <<"window_minutes">> => 30}}],
    {learned, Id} = fast_path:learn(<<"pump-x200">>, Ex, <<"4.2 bar">>, calls(Steps), undefined),
    {ok, _} = fast_path:set_status(Id, <<"committed">>),
    N = deep_calls(),
    {ok, R} = run(<<"Temperature over the last 60 minutes?">>, #{}),
    ?assertMatch(#{path := fast, procedure := Id}, R),
    ?assertEqual(N, deep_calls()),
    ?assertNotEqual(nomatch, binary:match(maps:get(reply, R), <<"over the last 60 min">>)),
    %% the stored procedure keeps its own example and arguments
    {ok, #{<<"steps">> := [#{<<"args">> := #{<<"window_minutes">> := 30}}]}} = procedure_store:get(Id),
    ok = procedure_store:delete(Id).

merges_by_signature() ->
    Ex = <<"How is the flow?">>,
    Args = #{<<"device">> => <<"pump-x200">>, <<"metric">> => <<"pressure_bar">>, <<"operation">> => <<"summary">>},
    S = fun(A) -> [#{<<"tool">> => <<"device_metrics">>, <<"args">> => A}] end,
    {learned, Id} = fast_path:learn(<<"pump-x200">>, Ex, <<"ok">>, calls(S(Args)), undefined),
    {merged, Id} = fast_path:learn(<<"pump-x200">>, Ex, <<"ok">>, calls(S(Args#{<<"window_minutes">> => 10})), undefined),
    {learned, Other} = fast_path:learn(<<"pump-x200">>, Ex, <<"ok">>,
                                       calls(S(Args#{<<"metric">> => <<"flow_lph">>})), undefined),
    {ok, #{<<"model_runs">> := 2}} = procedure_store:get(Id),
    [ok = procedure_store:delete(I) || I <- [Id, Other]].

request_specific_skipped() ->
    Text = <<"Die Pumpe muss nach 5000 Betriebsstunden gewartet werden, bitte planen.">>,
    Steps = [#{<<"tool">> => <<"ask_owner">>, <<"args">> => #{<<"owner">> => <<"pump-x100">>, <<"question">> => Text}}],
    ?assertEqual({skipped, request_specific},
                 fast_path:learn(<<"pump-x200">>, <<"Neue Mitteilung: ", Text/binary>>, <<"…"/utf8>>, calls(Steps), undefined)).

other_metric_not_matched() ->
    %% the trusted procedure learned from "What is the pressure now?"
    [#{<<"id">> := Id} | _] = [P || #{<<"example">> := ?ASK, <<"kind">> := <<"steps">>} = P <- procedure_store:list(<<"pump-x200">>)],
    {ok, _} = fast_path:set_status(Id, <<"committed">>),
    {ok, Pump} = device_profiles:get_profile(<<"pump-x200">>),
    Proc = element(2, procedure_store:get(Id)),
    ?assertMatch({none, {different_metrics, [<<"temp_c">>]}},
                 fast_path:select([{0.95, Proc}], Pump#{<<"metrics">> => maps:get(<<"metrics">>, Pump) ++
                                                           [#{<<"name">> => <<"temp_c">>}]},
                                  <<"What is the temperature now?">>)).

live_values_skipped() ->
    %% the model answered from the conversation, with no tool: values it did not read
    ?assertEqual({skipped, live_values},
                 fast_path:learn(<<"pump-x200">>, <<"How is the pump doing?">>, <<"Fine: pressure_bar is 4.2.">>, [], undefined)),
    ?assertEqual({skipped, live_values},
                 fast_path:learn(<<"pump-x200">>, <<"How is the pump doing?">>, <<"Fine, it runs at 4.2 bar.">>, [], undefined)),
    %% an answer with no live value is learned
    ?assertMatch({learned, _},
                 fast_path:learn(<<"pump-x200">>, <<"What does the pump do?">>, <<"It doses chlorine into the barrel.">>, [], undefined)).

consolidates() ->
    Base = #{<<"instance">> => <<"pump-x200">>, <<"example">> => <<"Is it ok?">>, <<"norm">> => <<"is it ok">>,
             <<"kind">> => <<"steps">>, <<"answer">> => null, <<"source_traces">> => [], <<"fast_traces">> => []},
    Step = fun(W) -> [#{<<"tool">> => <<"device_metrics">>,
                        <<"args">> => #{<<"metric">> => <<"pressure_bar">>, <<"window_minutes">> => W}}] end,
    ok = procedure_store:put_procedure(Base#{<<"id">> => <<"c1">>, <<"status">> => <<"progenitor">>, <<"steps">> => Step(5),
                                             <<"model_runs">> => 1, <<"uses">> => 0, <<"created_at">> => 1}),
    ok = procedure_store:put_procedure(Base#{<<"id">> => <<"c2">>, <<"status">> => <<"committed">>, <<"steps">> => Step(10),
                                             <<"model_runs">> => 2, <<"uses">> => 3, <<"created_at">> => 2}),
    ?assertEqual([<<"c1">>], fast_path:consolidate(<<"pump-x200">>)),
    {ok, #{<<"status">> := <<"committed">>, <<"model_runs">> := 3, <<"uses">> := 3, <<"merged">> := 1}} =
        procedure_store:get(<<"c2">>),
    ?assertEqual(not_found, procedure_store:get(<<"c1">>)),
    ok = procedure_store:delete(<<"c2">>).

model_quota() ->
    N = deep_calls(),
    Ask = <<"Anything unusual on the pump today?">>,
    {ok, #{path := deep}} = run(Ask, #{mode => deep, client => <<"quota-team">>}),
    {error, {quota_exceeded, model_calls, Retry, 1}} = run(Ask, #{mode => deep, client => <<"quota-team">>}),
    ?assert(is_integer(Retry) andalso Retry > 0),
    ?assertEqual(N + 1, deep_calls()),
    %% other teams and the operator are not affected
    {ok, #{path := deep}} = run(Ask, #{mode => deep, client => <<"other-team">>}),
    {ok, #{path := deep}} = run(Ask, #{mode => deep}),
    os:unsetenv("AGENTS_CLIENT_LIMITS"),
    persistent_term:erase({eagent_limits, config}).

%% -- helpers -------------------------------------------------------------------

%% Steps as an agent's tool calls, all succeeded.
calls(Steps) ->
    [#{tool => T, args => A, result => {ok, <<"{}">>}} || #{<<"tool">> := T, <<"args">> := A} <- Steps].


run(Msg, Opts) ->
    eagent_pipeline:run(<<"pump-x200">>, Msg, Opts#{deep => fun stub_model/1}).

%% Stands in for the agent: reads the pressure summary, as a model would.
stub_model(Msg) ->
    ets:update_counter(?DEEP_CALLS, n, 1),
    ets:insert(?DEEP_CALLS, {last_message, Msg}),
    ets:insert(?DEEP_CALLS, {last_work, eagent_chat:work()}),
    Args = #{<<"operation">> => <<"summary">>, <<"device">> => <<"pump-x200">>,
             <<"metric">> => <<"pressure_bar">>},
    Result = agent_tools:execute_tool(device_metrics, Args),
    {ok, <<"The pressure is normal.">>, [#{tool => <<"device_metrics">>, args => Args, result => Result}],
     undefined}.

%% As eagent_chat's deep path answers when no model is configured.
run_no_model(Msg) ->
    eagent_pipeline:run(<<"pump-x200">>, Msg,
                        #{deep => fun(_) -> {error, {no_model, <<"not configured (ANTODON_MODEL_URL)">>}} end}).

deep_calls() ->
    [{n, N}] = ets:lookup(?DEEP_CALLS, n),
    N.

%% A fresh process, replacing one another suite left running.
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

%% perceive's intent and adapt's strategy are in the trace, and the agent
%% gets the strategy (eagent_chat's work): a live question about the pump's
%% metric with its tools is a tool loop
strategy_reaches_agent() ->
    {ok, R} = run(<<"What is pressure_bar right now, exactly?">>, #{mode => deep}),
    [Seen] = [D || #{phase := perceive, data := D} <- maps:get(phase_trace, R)],
    ?assertMatch(#{intent := status, needs_tools := true}, Seen),
    [Adapt] = [D || #{phase := adapt, data := D} <- maps:get(phase_trace, R)],
    ?assertMatch(#{strategy := react, caller := #{id := <<"operator">>},
                   params := #{reasoning_depth := _, memory_breadth := _, max_plan_steps := _}}, Adapt),
    [{last_work, W}] = ets:lookup(?DEEP_CALLS, last_work),
    ?assertMatch(#{strategy := react, params := #{confidence := _}}, W).
