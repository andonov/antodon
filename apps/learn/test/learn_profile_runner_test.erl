%%% learn_profile_runner_test.erl
%%% Needs the agents app (same umbrella):  rebar3 eunit --module learn_profile_runner_test
-module(learn_profile_runner_test).
-include_lib("eunit/include/eunit.hrl").
-include("learn.hrl").

-export([init/2]).   %% fake OpenAI-compatible chat server

-define(L, learn_profile_runner_test_llm).
-define(LOG, learn_profile_runner_test_log).

all_test_() ->
    case code:which(learn_profile_runner) =/= non_existing andalso
         code:which(device_profiles) =/= non_existing of
        false -> {"skipped: needs the agents app", []};
        true  -> {setup, fun setup/0, fun cleanup/1,
                  fun(_) -> [{"knowledge prefix",              fun knowledge_prefix/0},
                             {"chat is a traced device run",   {timeout, 30, fun traced_run/0}},
                             {"learned rules reach the agent", {timeout, 30, fun rules_reach_agent/0}},
                             {"model failure: prepared explanation, no trace", {timeout, 30, fun model_failure/0}},
                             {"empty answer: prepared explanation, no trace", {timeout, 30, fun empty_answer/0}},
                             {"unknown profile",               fun unknown_profile/0},
                             {"learn cycle at threshold",      {timeout, 30, fun learns_at_threshold/0}},
                             {"learns when a run settles",     {timeout, 30, fun learns_on_settle/0}},
                             {"a confirmed answer goes fast",  {timeout, 30, fun confirmed_answer_goes_fast/0}},
                             {"feedback teaches a person's instance", {timeout, 30, fun feedback_drives_procedures/0}},
                             {"a verdict outlasts the metrics", {timeout, 30, fun verdict_outlasts_metrics/0}},
                             {"a busy engine does not hold up runs", {timeout, 30, fun busy_engine_does_not_block/0}},
                             {"an owner sees and decides its instance's rules", fun owner_rules/0},
                             {"rules of deleted instances retire", fun rules_of_deleted_instances/0}]
                  end}
    end.

setup() ->
    %% Antodon's model policy, as config/sys.config sets it (models:endpoint/2)
    application:set_env(models, endpoint_policy, {antodon_model, endpoint}),
    os:putenv("EAGENT_LEARN_CONTROL_PCT", "0"),        %% every run gets its rules: deterministic
    application:ensure_all_started(jiffy),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    ets:new(?LOG, [named_table, public, bag]),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile(
                                     [{'_', [{"/v1/chat/completions", ?MODULE, []}]}])}}),
    set_llm(ranch:get_port(?L)),
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/runner_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    os:putenv("AGENTS_PROFILES_DIR", Dir),
    os:putenv("AGENTS_PROCEDURES_DIR", filename:join(Dir, "procedures")),
    application:set_env(learn, metrics_settle_ms, 60_000),
    {ok, _} = application:ensure_all_started(models),
    {ok, _} = application:ensure_all_started(learn),
    Pids = [begin {ok, P} = F(), unlink(P), P end
            || F <- [fun() -> agent_tools:start_link(#{}) end, fun() -> agent_registry:start_link(#{}) end,
                     fun agent_supervisor:start_link/0, fun device_metrics:start_link/0,
                     fun device_profiles:start_link/0, fun procedure_store:start_link/0]],
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"pump-r">>, <<"name">> => <<"Pump R">>,
        <<"metrics">> => [#{<<"name">> => <<"pressure_bar">>, <<"min">> => 0, <<"max">> => 6}]}),
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    application:unset_env(models, endpoint_policy),     %% set by setup: not for the tests after
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    application:stop(learn),
    application:stop(models),
    cowboy:stop_listener(?L),
    ets:delete(?LOG),
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_PROCEDURES_DIR", "VLLM_BASE_URL", "LLM_MODEL"]],
    [application:unset_env(learn, K) || K <- [metrics_settle_ms, profile_learn_threshold]],
    file:del_dir_r(Dir).

knowledge_prefix() ->
    ?assertEqual(<<"hi">>, learn_profile_runner:with_knowledge(<<"hi">>, <<>>)),
    ?assertMatch(<<"[Rules learned", _/binary>>, learn_profile_runner:with_knowledge(<<"hi">>, <<"R1">>)).

traced_run() ->
    {ok, #{reply := <<"local answer">>, agent_id := <<"profile-pump-r">>, learning := true}} =
        learn_profile_runner:chat(<<"pump-r">>, <<"pressure ok?">>),
    [T] = learn_store:get_traces(whereis(learn_store), 10),
    ?assertMatch(#{device := <<"pump-r">>, profile := <<"pump-r">>}, T#trace.environment),
    ?assert(learn_signal:is_pending(T)),                      %% metrics signal: settles later
    ?assertEqual(<<"pressure ok?">>, T#trace.task_input).

rules_reach_agent() ->
    learn_store:store_knowledge(whereis(learn_store), #knowledge_item{
        item_id = <<"rule-0001">>, fix_type = checklist, content = <<"Check the bypass valve first.">>,
        applies_when = <<"pressure">>, priority = pinned, status = active,
        created_at = erlang:system_time(millisecond)}),
    {ok, _} = learn_profile_runner:chat(<<"pump-r">>, <<"pressure again">>),
    [Last | _] = lists:reverse(user_messages()),
    ?assertNotEqual(nomatch, binary:match(Last, <<"Check the bypass valve first.">>)),
    ?assertNotEqual(nomatch, binary:match(Last, <<"[Request]\npressure again">>)),
    %% the golden set asks with the same rules
    ?assertNotEqual(nomatch, binary:match(learn_profile_runner:knowledge_for(<<"pump-r">>, <<"pressure again">>),
                                          <<"Check the bypass valve first.">>)).

%% Antodon's setting (sys.config): a failed model call ends on the template path
with_template_on_failure(F) ->
    application:set_env(agents, template_on_model_failure, true),
    try F() after application:unset_env(agents, template_on_model_failure) end.

model_failure() -> with_template_on_failure(fun model_failure1/0).

model_failure1() ->
    Before = length(learn_store:get_traces(whereis(learn_store), 100)),
    %% a fresh agent bound to a closed port
    set_llm(9),
    {ok, _} = device_profiles:start_agent(<<"pump-r">>, #{restart => true}),
    try
        %% the model call fails: a prepared explanation that says so, untraced
        ?assertMatch({ok, #{path := template, model_error := <<"{model_call_failed,", _/binary>>,
                            template := #{cause := model_failed}}},
                     learn_profile_runner:chat(<<"pump-r">>, <<"anyone there?">>)),
        ?assertEqual(Before, length(learn_store:get_traces(whereis(learn_store), 100)))
    after
        set_llm(ranch:get_port(?L)),
        {ok, _} = device_profiles:start_agent(<<"pump-r">>, #{restart => true})
    end.

empty_answer() -> with_template_on_failure(fun empty_answer1/0).

empty_answer1() ->
    Before = length(learn_store:get_traces(whereis(learn_store), 100)),
    ?assertMatch({ok, #{path := template, model_error := <<"{model_call_failed,empty_answer}">>}},
                 learn_profile_runner:chat(<<"pump-r">>, <<"please say nothing">>)),
    ?assertEqual(Before, length(learn_store:get_traces(whereis(learn_store), 100))).

unknown_profile() ->
    ?assertEqual({error, not_found}, learn_profile_runner:chat(<<"nope">>, <<"x">>)).

%% At the threshold a learn cycle runs and analyses the settled runs; runs
%% still pending (earlier tests use a 60 s settle) are left for later.
learns_at_threshold() ->
    application:set_env(learn, metrics_settle_ms, 0),
    application:set_env(learn, profile_learn_threshold, 2),
    {ok, _} = learn_profile_runner:chat(<<"pump-r">>, <<"one">>),
    timer:sleep(300),                                   %% "one" settles
    {ok, _} = learn_profile_runner:chat(<<"pump-r">>, <<"two">>),
    Analyzed = fun(Input) ->
        [T] = [T || T <- learn_store:get_traces(whereis(learn_store), 100),
                    T#trace.task_input =:= Input],
        T#trace.analyzed
    end,
    wait(fun() -> Analyzed(<<"one">>) end, 500),
    ?assert(Analyzed(<<"one">>)),
    [P] = [T || T <- learn_store:get_traces(whereis(learn_store), 100),
                T#trace.task_input =:= <<"pressure ok?">>],
    ?assert(learn_signal:is_pending(P)),
    ?assertNot(P#trace.analyzed).

%% One chat, nobody chats afterwards: the run settles and the threshold
%% check fires from there.
learns_on_settle() ->
    application:set_env(learn, metrics_settle_ms, 200),
    application:set_env(learn, profile_learn_threshold, 1),
    {ok, _} = learn_profile_runner:chat(<<"pump-r">>, <<"settle me">>),
    Analyzed = fun() ->
        [T] = [T || T <- learn_store:get_traces(whereis(learn_store), 100),
                    T#trace.task_input =:= <<"settle me">>],
        T#trace.analyzed
    end,
    ?assertNot(Analyzed()),
    wait(Analyzed, 500),                 %% up to 15 s: the learn cycle runs asynchronously
    ?assert(Analyzed()).

%% The model's answer becomes a procedure; once the metrics signal scores
%% its run success, the same request is answered without the model, and
%% that fast run is traced for the procedure's maturity.
confirmed_answer_goes_fast() ->
    application:set_env(learn, metrics_settle_ms, 200),
    application:set_env(learn, profile_learn_threshold, 1000),
    {ok, #{path := deep, learned := #{learned := ProcId}}} =
        learn_profile_runner:chat(<<"pump-r">>, <<"status report">>),
    {ok, #{<<"status">> := <<"progenitor">>, <<"source_traces">> := [Source]}} = procedure_store:get(ProcId),
    {ok, _} = device_metrics:record(<<"pump-r">>, #{<<"pressure_bar">> => 3.0}, undefined),
    Scored = fun() -> learn_profile_runner:trace_outcome(Source) =:= success end,
    wait(Scored, 100),
    ?assert(Scored()),
    ModelCalls = length(user_messages()),
    {ok, #{path := fast, procedure := ProcId, reply := <<"local answer">>, learning := true}} =
        learn_profile_runner:chat(<<"pump-r">>, <<"Status report!">>),
    ?assertEqual(ModelCalls, length(user_messages())),
    {ok, #{<<"status">> := <<"committed">>, <<"fast_traces">> := [Fast]}} = procedure_store:get(ProcId),
    #trace{environment = Env} = learn_store:get_trace(whereis(learn_store), Fast),
    ?assertMatch(#{path := fast, procedure := ProcId, device := <<"pump-r">>, observe_only := true}, Env),
    %% the replay only answered: an observation, scored neutral at once, so the
    %% pressure leaving its range afterwards does not retire the procedure
    ?assertEqual(partial, learn_profile_runner:trace_outcome(Fast)),
    {ok, _} = device_metrics:record(<<"pump-r">>, #{<<"pressure_bar">> => 9.0}, undefined),
    timer:sleep(400),
    {ok, #{path := fast}} = learn_profile_runner:chat(<<"pump-r">>, <<"status report">>),
    ?assertMatch({ok, #{<<"status">> := <<"committed">>}}, procedure_store:get(ProcId)),
    ?assertEqual(unknown, learn_profile_runner:trace_outcome(<<"no-such-trace">>)).

%% No metrics to score a person's runs: feedback does it. A helpful verdict
%% on the model's run lets the next same request go fast; an unhelpful one
%% on that fast run retires the procedure.
feedback_drives_procedures() ->
    application:set_env(learn, metrics_settle_ms, 60_000),
    application:set_env(learn, profile_learn_threshold, 1000),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"ana">>, <<"name">> => <<"Ana">>,
                                            <<"kind">> => <<"person">>, <<"tools">> => []}),
    Ask = <<"what do I usually have for breakfast?">>,
    {ok, #{path := deep, run_id := Run, learned := #{learned := Proc}}} =
        learn_profile_runner:chat(<<"ana">>, Ask),
    ?assertEqual({error, not_this_instance}, learn_profile_runner:feedback(<<"pump-r">>, Run, true)),
    ?assertEqual({ok, success}, learn_profile_runner:feedback(<<"ana">>, Run, true)),
    {ok, #{path := fast, procedure := Proc, run_id := FastRun}} = learn_profile_runner:chat(<<"ana">>, Ask),
    ?assertEqual({ok, failure}, learn_profile_runner:feedback(<<"ana">>, FastRun, false)),
    {ok, #{path := deep}} = learn_profile_runner:chat(<<"ana">>, Ask),
    ?assertMatch({ok, #{<<"status">> := <<"retired">>}}, procedure_store:get(Proc)),
    ?assertEqual({error, unknown_run}, learn_profile_runner:feedback(<<"ana">>, <<"nope">>, true)).

%% A person's verdict is final: the device's metrics settling afterwards
%% (in range here, which would score success) do not replace it.
verdict_outlasts_metrics() ->
    application:set_env(learn, metrics_settle_ms, 300),
    application:set_env(learn, profile_learn_threshold, 1000),
    {ok, #{run_id := Run}} = learn_profile_runner:chat(<<"pump-r">>, <<"verdict first">>),
    ?assertEqual(pending, learn_profile_runner:trace_outcome(Run)),
    ?assertEqual({ok, failure}, learn_profile_runner:feedback(<<"pump-r">>, Run, false, <<"Close the bypass valve.">>)),
    %% the correction is what the learn cycle's analyzer reads
    #trace{outcome = #outcome{reasoning = Why}} = learn_store:get_trace(whereis(learn_store), Run),
    ?assertNotEqual(nomatch, binary:match(Why, <<"the correct answer is: Close the bypass valve.">>)),
    {ok, _} = device_metrics:record(<<"pump-r">>, #{<<"pressure_bar">> => 3.0}, undefined),
    timer:sleep(900),
    ?assertEqual(failure, learn_profile_runner:trace_outcome(Run)).

%% A learn cycle runs inside the engine and takes as long as its model calls;
%% chats must not wait for it. Here the engine is frozen outright.
busy_engine_does_not_block() ->
    application:set_env(learn, profile_learn_threshold, 1),
    Engine = learn_profile_runner:engine(),
    ok = sys:suspend(Engine),
    try
        T0 = erlang:monotonic_time(millisecond),
        {ok, #{path := deep, run_id := Run}} = learn_profile_runner:chat(<<"pump-r">>, <<"while it learns">>),
        ?assert(erlang:monotonic_time(millisecond) - T0 < 3000),
        ?assert(is_binary(Run))
    after
        sys:resume(Engine),
        application:set_env(learn, profile_learn_threshold, 1000)
    end.

%% fake chat server: logs the user message, answers with a fixed text
init(Req0, State) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    #{<<"messages">> := Ms} = jsx:decode(Body, [return_maps]),
    Last = maps:get(<<"content">>, lists:last(Ms)),
    ets:insert(?LOG, {user, erlang:unique_integer([monotonic]), Last}),
    %% "say nothing" in the request: content null, as vLLM sometimes answers
    Content = case binary:match(Last, <<"say nothing">>) of nomatch -> <<"local answer">>; _ -> null end,
    Resp = #{<<"choices">> => [#{<<"index">> => 0, <<"finish_reason">> => <<"stop">>,
                                 <<"message">> => #{<<"role">> => <<"assistant">>,
                                                    <<"content">> => Content}}]},
    {ok, cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Resp), Req1), State}.

user_messages() ->
    [M || {_, _, M} <- lists:keysort(2, ets:tab2list(?LOG))].

set_llm(Port) ->
    os:putenv("VLLM_BASE_URL", "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/v1"),
    os:putenv("LLM_MODEL", "local-test").

wait(_, 0) -> ok;
wait(F, N) -> case F() of true -> ok; false -> receive after 30 -> wait(F, N - 1) end end.

rules_of_deleted_instances() ->
    Store = whereis(learn_store),
    Rule = fun(Id, Tags) -> learn_store:store_knowledge(Store, #knowledge_item{
                                item_id = Id, fix_type = checklist, content = <<"x">>, applies_when = <<"y">>,
                                status = active, tags = Tags, created_at = erlang:system_time(millisecond)}) end,
    Status = fun(Id) -> (learn_store:get_item(Store, Id))#knowledge_item.status end,
    Rule(<<"r-gone">>, [<<"instance:no-such-instance">>]),
    Rule(<<"r-kept">>, [<<"instance:pump-r">>]),
    Rule(<<"r-both">>, [<<"instance:pump-r">>, <<"instance:no-such-instance">>]),
    ?assertEqual(1, learn_profile_runner:retire_orphan_rules()),
    ?assertNotEqual(active, Status(<<"r-gone">>)),
    ?assertEqual(active, Status(<<"r-kept">>)),
    ?assertEqual(active, Status(<<"r-both">>)),
    %% deleting an instance retires the rules learned only for it
    Rule(<<"r-pump">>, [<<"instance:pump-r">>]),
    ?assertEqual(2, learn_profile_runner:forget_instance(<<"pump-r">>)),
    ?assertNotEqual(active, Status(<<"r-pump">>)),
    ?assertEqual(active, Status(<<"r-both">>)).

owner_rules() ->
    Store = whereis(learn_store),
    learn_store:store_knowledge(Store, #knowledge_item{
        item_id = <<"r-owner">>, fix_type = checklist, content = <<"Read PT-7 before answering.">>,
        applies_when = <<"pressure">>, status = active, tags = [<<"instance:pump-r">>],
        created_at = erlang:system_time(millisecond), validation_improvement = 0.5}),
    learn_store:store_knowledge(Store, #knowledge_item{
        item_id = <<"r-other">>, fix_type = checklist, content = <<"x">>, applies_when = <<"y">>,
        status = active, tags = [<<"instance:someone-else">>], created_at = erlang:system_time(millisecond)}),
    Mine = learn_profile_runner:rules_of(<<"pump-r">>),
    ?assertMatch([#{id := <<"r-owner">>, status := active, validation_improvement := 0.5, times_used := 0,
                    success_rate := null}], [R || #{id := <<"r-owner">>} = R <- Mine]),
    ?assertEqual([], [R || #{id := <<"r-other">>} = R <- Mine]),
    %% retire, then approve again
    ?assertMatch({ok, #{status := deprecated}}, learn_profile_runner:set_rule_status(<<"pump-r">>, <<"r-owner">>, <<"deprecated">>)),
    ?assertMatch({ok, #{status := active}}, learn_profile_runner:set_rule_status(<<"pump-r">>, <<"r-owner">>, <<"active">>)),
    %% another instance's rule is not this owner's to decide
    ?assertEqual(not_found, learn_profile_runner:set_rule_status(<<"pump-r">>, <<"r-other">>, <<"deprecated">>)),
    ?assertMatch({error, {invalid, <<"status">>, _}}, learn_profile_runner:set_rule_status(<<"pump-r">>, <<"r-owner">>, <<"pinned">>)),
    %% leave no rule of an instance that does not exist (the next test counts them)
    ok = learn_store:deprecate(Store, <<"r-other">>, <<"test">>),
    ok = learn_store:deprecate(Store, <<"r-owner">>, <<"test">>).
