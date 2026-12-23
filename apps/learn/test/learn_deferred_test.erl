%%% learn_deferred_test.erl — pending outcomes + deferred evaluation
-module(learn_deferred_test).
-include_lib("eunit/include/eunit.hrl").
-include("learn.hrl").

-behaviour(learn_signal).
-export([evaluate/1]).   %% this module is the engine's (pending) signal

-define(SEEN, learn_deferred_test_seen).

pending_convention_test() ->
    P = learn_signal:pending(<<"device_metrics">>),
    ?assert(learn_signal:is_pending(P)),
    ?assert(learn_signal:is_pending(#trace{trace_id = <<"t">>, task_input = <<>>, created_at = 0,
                                               outcome = P})),
    ?assertNot(learn_signal:is_pending(#outcome{status = success, signal_source = <<"llm_judge">>})),
    ?assertNot(learn_signal:is_pending(#outcome{status = success, signal_source = <<"x">>})),
    ?assertNot(learn_signal:is_pending(undefined)).

flow_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [{"environment reaches the signal",          fun env_reaches_signal/0},
                {"pending: no effectiveness, not learned",  fun pending_is_held_back/0},
                {"deferred finish applies the outcome",     fun finish_applies_outcome/0},
                {"control runs: no effectiveness update",   fun control_run_untouched/0},
                {"schedule runs after the delay",           fun schedule_runs_later/0},
                {"on_done sees the stored final trace",     fun on_done_called/0},
                {"a correction after the trace was analysed opens it again", fun correction_reopens/0},
                {"a correction during its analysis keeps it open", fun correction_during_analysis/0},
                {"a signal never overwrites a person's verdict that came meanwhile", fun no_lost_verdict/0}] end}.

setup() ->
    application:ensure_all_started(jiffy),
    ets:new(?SEEN, [named_table, public, bag]),
    {ok, Store} = learn_kstore:start_link(), unlink(Store),
    learn_store:store_knowledge(Store, #knowledge_item{
        item_id = <<"k1">>, fix_type = checklist, content = <<"Check the pressure first.">>,
        applies_when = <<"pump questions">>, priority = pinned, status = active,
        created_at = erlang:system_time(millisecond)}),
    {ok, Engine} = learn_engine:start_link(#engine_config{
        name = deferred_test_engine, model = <<"m">>,
        vllm_base_url = <<"http://localhost:9999/v1">>, vllm_api_key = <<"none">>,
        signal_mod = ?MODULE, analyzer_mod = learn_stub_analyzer,
        injector_mod = learn_kstore_injector, validator_mod = learn_human_validator,
        tracer_mod = learn_generic_llm_tracer, injection_enabled = true}),
    unlink(Engine),
    #{store => Store, engine => Engine}.

cleanup(#{store := Store, engine := Engine}) ->
    gen_server:stop(Engine),
    gen_server:stop(Store),
    ets:delete(?SEEN).

%% Signal: remember what it was given, defer the verdict.
evaluate(#trace{trace_id = Id, environment = Env}) ->
    ets:insert(?SEEN, {Id, Env}),
    learn_signal:pending(<<"test">>).

env_reaches_signal() ->
    Out = learn_engine:trace_call(engine(), fun(_Task, _Knowledge) -> <<"done">> end,
                                       [<<"Is the pump ok?">>],
                                       #{auto_inject => true,
                                         environment => #{device => <<"pump-1">>}}),
    ?assertEqual(<<"done">>, Out),
    [{Id, Env}] = ets:tab2list(?SEEN),
    ?assertEqual(<<"pump-1">>, maps:get(device, Env)),
    Stored = learn_store:get_trace(store(), Id),
    ?assertEqual(<<"pump-1">>, maps:get(device, Stored#trace.environment)),
    ?assertEqual([<<"k1">>], Stored#trace.injected_knowledge).

pending_is_held_back() ->
    [{Id, _}] = ets:tab2list(?SEEN),
    ?assert(learn_signal:is_pending(learn_store:get_trace(store(), Id))),
    ?assertMatch(#knowledge_item{times_injected = 0}, item()),
    Report = learn:learn(engine()),
    ?assertEqual(0, Report#learning_report.traces_analyzed).

finish_applies_outcome() ->
    [{Id, _}] = ets:tab2list(?SEEN),
    Final = #outcome{status = success, score = 0.9, signal_source = <<"device_metrics">>,
                     reasoning = <<"pressure back in range">>},
    ?assertEqual(Final, learn_deferred:finish(Id, fun(_) -> Final end)),
    ?assertEqual(Final, (learn_store:get_trace(store(), Id))#trace.outcome),
    ?assertMatch(#knowledge_item{times_injected = 1, times_helped = 1}, item()),
    Report = learn:learn(engine()),
    ?assert(Report#learning_report.traces_analyzed >= 1).

control_run_untouched() ->
    Before = item(),
    Id = <<"control-trace">>,
    learn_store:store_trace(store(), #trace{
        trace_id = Id, task_input = <<"x">>, created_at = erlang:system_time(millisecond),
        injected_knowledge = [<<"k1">>], environment = #{is_control => true},
        outcome = learn_signal:pending(<<"test">>)}),
    #outcome{status = success} =
        learn_deferred:finish(Id, fun(_) -> #outcome{status = success, score = 1.0} end),
    ?assertEqual(Before#knowledge_item.times_injected, (item())#knowledge_item.times_injected).

schedule_runs_later() ->
    Id = <<"scheduled-trace">>,
    learn_store:store_trace(store(), #trace{
        trace_id = Id, task_input = <<"x">>, created_at = erlang:system_time(millisecond),
        outcome = learn_signal:pending(<<"test">>)}),
    Self = self(),
    learn_deferred:schedule(Id, 150, fun(_) ->
        Self ! evaluated, #outcome{status = failure, score = 0.1} end),
    ?assert(learn_signal:is_pending(learn_store:get_trace(store(), Id))),
    receive evaluated -> ok after 2000 -> ?assert(false) end,
    timer:sleep(50),
    ?assertMatch(#trace{outcome = #outcome{status = failure}}, learn_store:get_trace(store(), Id)).

on_done_called() ->
    Id = <<"done-trace">>,
    learn_store:store_trace(store(), #trace{
        trace_id = Id, task_input = <<"x">>, created_at = erlang:system_time(millisecond),
        outcome = learn_signal:pending(<<"test">>)}),
    Self = self(),
    learn_deferred:schedule(Id, 10, fun(_) -> #outcome{status = success, score = 0.9} end,
        #{on_done => fun(T) ->
            Self ! {done, T, learn_store:get_trace(whereis(learn_store), Id)} end}),
    receive
        {done, Final, Stored} ->
            ?assertMatch(#trace{outcome = #outcome{status = success}}, Final),
            ?assertEqual(Final, Stored)
    after 3000 -> ?assert(false)
    end.

store() -> whereis(learn_store).
engine() -> whereis(deferred_test_engine).
item() -> learn_store:get_item(store(), <<"k1">>).

%% a run judged a success at once and analysed by a learn cycle, then
%% corrected by a person: the next cycle must learn from the correction
correction_reopens() ->
    Put = fun(Id, Status) ->
              learn_store:store_trace(store(), #trace{trace_id = Id, task_input = <<"q">>, created_at = 1,
                                                      environment = #{}, analyzed = true,
                                                      outcome = #outcome{status = Status, signal_source = <<"read">>}})
          end,
    Human = fun(Status) -> fun(_) -> #outcome{status = Status, signal_source = <<"human_feedback">>} end end,
    Put(<<"re1">>, success),
    #outcome{status = failure} = learn_deferred:finish(<<"re1">>, Human(failure), #{human => true}),
    ?assertMatch(#trace{analyzed = false, outcome = #outcome{status = failure}}, learn_store:get_trace(store(), <<"re1">>)),
    %% confirmed right: nothing new to learn, it stays analysed
    Put(<<"re2">>, success),
    learn_deferred:finish(<<"re2">>, Human(success), #{human => true}),
    ?assertMatch(#trace{analyzed = true}, learn_store:get_trace(store(), <<"re2">>)),
    %% scored partial when analysed (read-only answers often are), then corrected
    Put(<<"re4">>, partial),
    learn_deferred:finish(<<"re4">>, Human(failure), #{human => true}),
    ?assertMatch(#trace{analyzed = false}, learn_store:get_trace(store(), <<"re4">>)),
    %% a failure by a signal when analysed, then a person's correction: new to learn from
    Put(<<"re3">>, failure),
    learn_deferred:finish(<<"re3">>, Human(failure), #{human => true}),
    ?assertMatch(#trace{analyzed = false}, learn_store:get_trace(store(), <<"re3">>)),
    %% the same person's verdict again: nothing new, it stays analysed
    learn_store:mark_trace_analyzed(store(), <<"re3">>),
    learn_deferred:finish(<<"re3">>, Human(failure), #{human => true}),
    ?assertMatch(#trace{analyzed = true}, learn_store:get_trace(store(), <<"re3">>)).

%% a learn cycle reads a trace (partial), a person corrects it while the
%% cycle's model call runs, then the cycle marks it analysed: it must stay
%% open, since the analysis never saw the correction
correction_during_analysis() ->
    Seen = #outcome{status = partial, signal_source = <<"read">>},
    learn_store:store_trace(store(), #trace{trace_id = <<"ra1">>, task_input = <<"q">>, created_at = 1,
                                            environment = #{}, outcome = Seen}),
    #outcome{status = failure} = learn_deferred:finish(<<"ra1">>,
        fun(_) -> #outcome{status = failure, signal_source = <<"human_feedback">>} end, #{human => true}),
    learn_store:mark_trace_analyzed(store(), <<"ra1">>, Seen),
    ?assertMatch(#trace{analyzed = false, outcome = #outcome{status = failure}}, learn_store:get_trace(store(), <<"ra1">>)),
    %% marked with the outcome it has now: analysed
    #trace{outcome = Now} = learn_store:get_trace(store(), <<"ra1">>),
    learn_store:mark_trace_analyzed(store(), <<"ra1">>, Now),
    ?assertMatch(#trace{analyzed = true}, learn_store:get_trace(store(), <<"ra1">>)).

%% the answer's own judgement (a spawned signal) reads the trace, and while it
%% decides, a person's verdict comes in: the signal's write must not replace
%% it (the learning live test lost six corrections this way)
no_lost_verdict() ->
    learn_store:store_trace(store(), #trace{trace_id = <<"lv1">>, task_input = <<"q">>, created_at = 1,
                                            environment = #{}, outcome = #outcome{status = partial}}),
    Human = #outcome{status = failure, signal_source = <<"human_feedback">>},
    Signal = fun(_) ->
                 %% the person answers while the signal is deciding
                 #outcome{status = failure} = learn_deferred:finish(<<"lv1">>, fun(_) -> Human end, #{human => true}),
                 #outcome{status = success, signal_source = <<"answer_quality">>}
             end,
    ?assertMatch(#outcome{status = failure, signal_source = <<"human_feedback">>}, learn_deferred:finish(<<"lv1">>, Signal, #{})),
    ?assertMatch(#trace{outcome = #outcome{status = failure, signal_source = <<"human_feedback">>}},
                 learn_store:get_trace(store(), <<"lv1">>)).
