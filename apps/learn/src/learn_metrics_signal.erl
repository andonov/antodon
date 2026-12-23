%% learn_metrics_signal.erl
%% Outcome signal from a device's metrics (the agents app's device_metrics): did
%% the target's metrics end up where they should after the agent acted?
%%
%% Use it as the engine's signal_mod and pass the device in the run:
%%   learn:trace_call(Engine, Fun, [Input],
%%       #{environment => #{device => <<"pump-x200">>}})
%%
%% Per-run environment keys (all optional except device):
%%   observe_only  true: the run only read the target (a read-only fast
%%                 replay); scored partial at once, never by the metrics
%%   device        device id in device_metrics
%%   metric_goals  [#{metric, min?, max?} | #{metric, direction => decrease | increase}]
%%                 default: the min/max of the device profile's metrics
%%   settle_ms     wait after the run before judging   (default 60 s)
%%   baseline_ms   window before the run to compare to (default 5 min)
%%   on_settled    {M, F, A}: apply(M, F, A) once the final outcome is stored
%%                 (the profile runner uses it to check its learn threshold)
%% Defaults can also be set as agentlearn app env: metrics_settle_ms,
%% metrics_baseline_ms, metrics_signal_fallback.
%%
%% The outcome is deferred: evaluate/1 returns a pending outcome and the
%% real one is computed settle_ms later (learn_deferred). Runs without
%% a device go to the fallback signal (default learn_vllm_judge).
%%
%% Scoring, per goal with data:
%%   range      share of post-run samples inside [min, max]
%%   direction  0.5 + 2.5 × relative change of the mean (before → after) in
%%              the wanted direction, clamped to 0..1 (a 20% move scores 1.0)
%% Overall: mean of goal scores; >= 0.7 success, < 0.4 failure, else partial.
%% No data in the windows: partial 0.5, so a quiet device is not punished.
-module(learn_metrics_signal).
-behaviour(learn_signal).

-include("learn.hrl").

-export([evaluate/1, score/4, goals_for/2, resume_pending/0]).

-define(SOURCE, <<"device_metrics">>).

evaluate(#trace{environment = #{observe_only := true}}) ->
    %% an answer that only read the target cannot have changed it: what the
    %% device does afterwards is not this run's outcome (neutral, not judged)
    #outcome{status = ?OUTCOME_PARTIAL, score = 0.5, signal_source = <<?SOURCE/binary, ":observation">>,
             reasoning = <<"a read-only answer does not change the device">>};
evaluate(#trace{environment = Env} = Trace) ->
    case maps:get(device, Env, undefined) of
        Device when is_binary(Device) ->
            schedule_eval(Trace, Device, erlang:system_time(millisecond)),
            learn_signal:pending(?SOURCE);
        _ ->
            Fallback = application:get_env(learn, metrics_signal_fallback, learn_vllm_judge),
            Fallback:evaluate(Trace)
    end.

%% After a restart: re-schedule stored traces still pending from this signal
%% (their timers were lost). The run's end time is not stored, so its start
%% stands in for it; for a chat that is seconds earlier. Returns how many.
-spec resume_pending() -> non_neg_integer().
resume_pending() ->
    case whereis(learn_store) of
        undefined -> 0;
        Store ->
            Pending = [T || T <- learn_store:get_traces(Store, 100_000),
                            learn_signal:is_pending(T),
                            (T#trace.outcome)#outcome.signal_source =:= <<?SOURCE/binary, ":pending">>,
                            is_binary(maps:get(device, T#trace.environment, undefined))],
            [schedule_eval(T, maps:get(device, T#trace.environment), T#trace.created_at) || T <- Pending],
            length(Pending)
    end.

schedule_eval(#trace{environment = Env} = Trace, Device, RunEnd) ->
    Settle = setting(settle_ms, Env, metrics_settle_ms, 60_000),
    Baseline = setting(baseline_ms, Env, metrics_baseline_ms, 300_000),
    Goals = goals_for(Device, Env),
    Windows = #{before => {Trace#trace.created_at - Baseline, Trace#trace.created_at},
                'after' => {RunEnd, RunEnd + Settle}},
    Done = case maps:get(on_settled, Env, undefined) of
        {M, F, A} when is_atom(M), is_atom(F), is_list(A) -> #{on_done => fun(_) -> apply(M, F, A) end};
        _ -> #{}
    end,
    Delay = max(0, RunEnd + Settle - erlang:system_time(millisecond)),
    learn_deferred:schedule(Trace#trace.trace_id, Delay,
        fun(#trace{outcome = #outcome{signal_source = <<"answer_quality">>} = Judged}) ->
               Judged;                    %% a read-only answer, judged by itself (learn_profile_runner)
           (_Stored) -> score(Device, Goals, Windows, fun read/4)
        end, Done).

%% Goals from the run, else from the device profile's metric ranges.
goals_for(Device, Env) ->
    case maps:get(metric_goals, Env, undefined) of
        Goals when is_list(Goals) -> Goals;
        _ ->
            case catch device_profiles:get_profile(Device) of
                {ok, #{<<"metrics">> := Ms}} ->
                    [maps:filter(fun(_, V) -> V =/= undefined end,
                                 #{metric => maps:get(<<"name">>, M),
                                   min => maps:get(<<"min">>, M, undefined),
                                   max => maps:get(<<"max">>, M, undefined)})
                     || M <- Ms, maps:is_key(<<"min">>, M) orelse maps:is_key(<<"max">>, M)];
                _ -> []
            end
    end.

%% Pure scoring; Read(Device, Metric, From, To) -> [Value].
-spec score(binary(), [map()], map(), fun()) -> #outcome{}.
score(Device, Goals, #{before := {B0, B1}, 'after' := {A0, A1}}, Read) ->
    Scored = [score_goal(G, Read(Device, metric(G), B0, B1), Read(Device, metric(G), A0, A1))
              || G <- Goals],
    WithData = [{S, Why} || {S, Why} <- Scored, S =/= no_data],
    Reasons = [Why || {_, Why} <- Scored],
    case {Goals, WithData} of
        {[], _} ->
            outcome(?OUTCOME_PARTIAL, 0.5, [<<"no metric goals: set metric_goals or min/max in the device profile">>]);
        {_, []} ->
            outcome(?OUTCOME_PARTIAL, 0.5, Reasons);
        _ ->
            Mean = lists:sum([S || {S, _} <- WithData]) / length(WithData),
            Status = if Mean >= 0.7 -> ?OUTCOME_SUCCESS;
                        Mean < 0.4  -> ?OUTCOME_FAILURE;
                        true        -> ?OUTCOME_PARTIAL
                     end,
            outcome(Status, round3(Mean), Reasons)
    end.

score_goal(#{direction := Dir} = G, Before, After) when Before =/= [], After =/= [] ->
    MB = mean(Before), MA = mean(After),
    Rel = (MA - MB) / max(abs(MB), 1.0e-9),
    Improvement = case Dir of decrease -> -Rel; increase -> Rel end,
    S = clamp(0.5 + 2.5 * Improvement),
    {S, fmt("~s: mean ~s -> ~s (want ~s), score ~s",
            [metric(G), num(MB), num(MA), Dir, num(S)])};
score_goal(#{direction := _} = G, _, _) ->
    {no_data, fmt("~s: not enough samples before and after the run", [metric(G)])};
score_goal(G, Before, After) when After =/= [] ->
    Lo = maps:get(min, G, undefined), Hi = maps:get(max, G, undefined),
    S = in_range(After, Lo, Hi),
    BeforeTxt = case Before of
        [] -> <<>>;
        _  -> fmt(" (before: ~s)", [pct(in_range(Before, Lo, Hi))])
    end,
    {S, fmt("~s: ~s of samples in range ~s after the run~s",
            [metric(G), pct(S), range_txt(Lo, Hi), BeforeTxt])};
score_goal(G, _, _) ->
    {no_data, fmt("~s: no samples after the run", [metric(G)])}.

%% -- Internal -----------------------------------------------------------------

read(Device, Metric, From, To) ->
    [V || {T, V} <- device_metrics:recent(Device, Metric, #{since => From, limit => 1_000_000}),
          T =< To].

outcome(Status, Score, Reasons) ->
    #outcome{status = Status, score = Score, signal_source = ?SOURCE,
             reasoning = iolist_to_binary(lists:join(<<"; ">>, Reasons))}.

in_range(Values, Lo, Hi) ->
    In = [V || V <- Values, (Lo =:= undefined orelse V >= Lo), (Hi =:= undefined orelse V =< Hi)],
    length(In) / length(Values).

metric(#{metric := M}) -> M.

setting(Key, Env, AppKey, Default) ->
    case maps:get(Key, Env, undefined) of
        V when is_integer(V), V >= 0 -> V;
        _ -> application:get_env(learn, AppKey, Default)
    end.

mean(L) -> lists:sum(L) / length(L).
clamp(X) -> max(0.0, min(1.0, X)).
round3(X) -> round(X * 1000) / 1000.
num(X) when is_integer(X) -> integer_to_binary(X);
num(X) -> float_to_binary(round3(X), [short]).
pct(F) -> <<(integer_to_binary(round(F * 100)))/binary, "%">>.
range_txt(undefined, Hi) -> fmt("<= ~s", [num(Hi)]);
range_txt(Lo, undefined) -> fmt(">= ~s", [num(Lo)]);
range_txt(Lo, Hi) -> fmt("~s..~s", [num(Lo), num(Hi)]).
fmt(F, A) -> iolist_to_binary(io_lib:format(F, A)).
