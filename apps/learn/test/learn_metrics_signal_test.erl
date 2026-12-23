%%% learn_metrics_signal_test.erl
%%% Needs the agents app (same umbrella):  rebar3 eunit --module learn_metrics_signal_test
%%% Without it the tests are skipped.
-module(learn_metrics_signal_test).
-include_lib("eunit/include/eunit.hrl").
-include("learn.hrl").

-define(W, #{before => {0, 100}, 'after' => {200, 300}}).

all_test_() ->
    case code:which(learn_metrics_signal) =/= non_existing andalso
         code:which(device_metrics) =/= non_existing of
        false -> {"skipped: needs the agents app", []};
        true  -> [scoring(), live()]
    end.

%% -- pure scoring ---------------------------------------------------------------

scoring() ->
    {"scoring", [
        fun range_all_in/0, fun range_partly_out/0, fun decrease_improves/0,
        fun increase_wrong_way/0, fun mixed_and_missing_data/0, fun no_data/0, fun no_goals/0
    ]}.

reader(Data) ->
    fun(_Dev, M, From, _To) -> maps:get({M, From}, Data, []) end.

range_all_in() ->
    O = learn_metrics_signal:score(<<"d">>, [#{metric => <<"p">>, min => 0, max => 6}], ?W,
                                        reader(#{{<<"p">>, 200} => [5.0, 5.5]})),
    ?assertMatch(#outcome{status = success, score = 1.0, signal_source = <<"device_metrics">>}, O),
    ?assertNotEqual(nomatch, binary:match(O#outcome.reasoning, <<"100% of samples in range 0..6">>)).

range_partly_out() ->
    O = learn_metrics_signal:score(<<"d">>, [#{metric => <<"p">>, max => 6}], ?W,
                                        reader(#{{<<"p">>, 0} => [7.0, 8.0],
                                                 {<<"p">>, 200} => [5.0, 7.0, 7.5, 8.0]})),
    ?assertMatch(#outcome{status = failure, score = 0.25}, O),
    ?assertNotEqual(nomatch, binary:match(O#outcome.reasoning, <<"(before: 0%)">>)).

decrease_improves() ->
    %% 10.0 -> 8.0 is a 20% decrease: full score
    O = learn_metrics_signal:score(<<"d">>, [#{metric => <<"err">>, direction => decrease}], ?W,
                                        reader(#{{<<"err">>, 0} => [10.0], {<<"err">>, 200} => [8.0]})),
    ?assertMatch(#outcome{status = success, score = 1.0}, O).

increase_wrong_way() ->
    O = learn_metrics_signal:score(<<"d">>, [#{metric => <<"rate">>, direction => increase}], ?W,
                                        reader(#{{<<"rate">>, 0} => [100.0], {<<"rate">>, 200} => [90.0]})),
    ?assertMatch(#outcome{status = failure, score = 0.25}, O).

mixed_and_missing_data() ->
    Goals = [#{metric => <<"p">>, max => 6}, #{metric => <<"quiet">>, max => 1}],
    O = learn_metrics_signal:score(<<"d">>, Goals, ?W, reader(#{{<<"p">>, 200} => [1.0]})),
    ?assertMatch(#outcome{status = success, score = 1.0}, O),            %% quiet metric doesn't count
    ?assertNotEqual(nomatch, binary:match(O#outcome.reasoning, <<"quiet: no samples after the run">>)).

no_data() ->
    ?assertMatch(#outcome{status = partial, score = 0.5},
                 learn_metrics_signal:score(<<"d">>, [#{metric => <<"p">>, max => 6}], ?W, reader(#{}))).

no_goals() ->
    O = learn_metrics_signal:score(<<"d">>, [], ?W, reader(#{})),
    ?assertMatch(#outcome{status = partial, score = 0.5}, O),
    ?assertNotEqual(nomatch, binary:match(O#outcome.reasoning, <<"no metric goals">>)).

%% -- live: device_metrics + store + deferred update ----------------------------

live() ->
    {setup, fun setup_live/0, fun cleanup_live/1,
     fun(_) -> [{timeout, 30, fun deferred_outcome_from_metrics/0},
                {timeout, 30, fun resume_after_restart/0},
                fun goals_from_profile/0,
                fun no_device_uses_fallback/0] end}.

setup_live() ->
    application:ensure_all_started(jiffy),
    meck:new(fallback_signal, [non_strict, no_link]),
    meck:expect(fallback_signal, evaluate, 1, #outcome{status = success, score = 0.8,
                                                       signal_source = <<"fallback">>}),
    application:set_env(learn, metrics_signal_fallback, fallback_signal),
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/msig_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    os:putenv("AGENTS_PROFILES_DIR", Dir),
    Pids = [begin {ok, P} = F(), unlink(P), P end
            || F <- [fun learn_kstore:start_link/0, fun device_metrics:start_link/0,
                     fun() -> agent_tools:start_link(#{}) end, fun device_profiles:start_link/0]],
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"pump-9">>, <<"name">> => <<"Pump 9">>,
        <<"metrics">> => [#{<<"name">> => <<"pressure_bar">>, <<"min">> => 0, <<"max">> => 6},
                          #{<<"name">> => <<"rpm">>}]}),
    {Dir, Pids}.

cleanup_live({Dir, Pids}) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    meck:unload([fallback_signal]),
    application:unset_env(learn, metrics_signal_fallback),
    os:unsetenv("AGENTS_PROFILES_DIR"),
    file:del_dir_r(Dir).

%% Pressure is too high before the run and back in range after it: the trace
%% is pending at first, then gets a success outcome from the metrics.
deferred_outcome_from_metrics() ->
    Store = whereis(learn_store),
    Now = erlang:system_time(millisecond),
    {ok, _} = device_metrics:record(<<"pump-9">>, #{<<"pressure_bar">> => 7.5}, Now - 2000),
    Trace = #trace{trace_id = <<"run-1">>, task_input = <<"lower the pressure">>, created_at = Now - 1000,
                   environment = #{device => <<"pump-9">>, settle_ms => 400}},
    Pending = learn_metrics_signal:evaluate(Trace),
    ?assert(learn_signal:is_pending(Pending)),
    learn_store:store_trace(Store, Trace#trace{outcome = Pending}),     %% what the engine does
    {ok, _} = device_metrics:record(<<"pump-9">>, #{<<"pressure_bar">> => 5.2}, undefined),
    {ok, _} = device_metrics:record(<<"pump-9">>, #{<<"pressure_bar">> => 4.9}, undefined),
    wait(fun() -> not learn_signal:is_pending(learn_store:get_trace(Store, <<"run-1">>)) end, 100),
    #trace{outcome = O} = learn_store:get_trace(Store, <<"run-1">>),
    ?assertMatch(#outcome{status = success, score = 1.0, signal_source = <<"device_metrics">>}, O),
    ?assertNotEqual(nomatch, binary:match(O#outcome.reasoning, <<"(before: 0%)">>)).

%% A pending trace restored from disk has no timer: resume_pending/0
%% schedules it for the end of its settle period.
resume_after_restart() ->
    Store = whereis(learn_store),
    Now = erlang:system_time(millisecond),
    learn_store:store_trace(Store, #trace{
        trace_id = <<"restored">>, task_input = <<"x">>, created_at = Now - 100,
        environment = #{device => <<"pump-9">>, settle_ms => 300},
        outcome = learn_signal:pending(<<"device_metrics">>)}),
    learn_store:store_trace(Store, #trace{                     %% someone else's pending: untouched
        trace_id = <<"other">>, task_input = <<"x">>, created_at = Now,
        environment = #{device => <<"pump-9">>}, outcome = learn_signal:pending(<<"other">>)}),
    {ok, _} = device_metrics:record(<<"pump-9">>, #{<<"pressure_bar">> => 3.0}, undefined),
    ?assert(learn_metrics_signal:resume_pending() >= 1),
    wait(fun() -> not learn_signal:is_pending(learn_store:get_trace(Store, <<"restored">>)) end, 100),
    ?assertMatch(#trace{outcome = #outcome{status = success, signal_source = <<"device_metrics">>}},
                 learn_store:get_trace(Store, <<"restored">>)),
    ?assert(learn_signal:is_pending(learn_store:get_trace(Store, <<"other">>))).

goals_from_profile() ->
    ?assertEqual([#{metric => <<"pressure_bar">>, min => 0, max => 6}],
                 learn_metrics_signal:goals_for(<<"pump-9">>, #{})),
    Own = [#{metric => <<"rpm">>, direction => increase}],
    ?assertEqual(Own, learn_metrics_signal:goals_for(<<"pump-9">>, #{metric_goals => Own})),
    ?assertEqual([], learn_metrics_signal:goals_for(<<"unknown">>, #{})).

no_device_uses_fallback() ->
    ?assertMatch(#outcome{signal_source = <<"fallback">>},
                 learn_metrics_signal:evaluate(#trace{trace_id = <<"x">>, task_input = <<>>,
                                                           created_at = 0, environment = #{}})).

wait(_, 0) -> ok;
wait(F, N) -> case F() of true -> ok; false -> receive after 20 -> wait(F, N - 1) end end.
