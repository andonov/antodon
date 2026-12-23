%% learn_deferred.erl
%% Finishes traces whose signal returned learn_signal:pending/1.
%%
%% schedule(TraceId, DelayMs, EvalFun) waits DelayMs in its own process, then
%% loads the stored trace, computes the real outcome with EvalFun(Trace),
%% stores the trace with that outcome and updates the effectiveness of the
%% knowledge injected into the run (skipped for control runs) — the steps the
%% engine leaves out while an outcome is pending.
%%
%% Pending traces live only in memory: a restart before the delay ends leaves
%% them pending, and the learn cycle never picks them up.
%%
%% Human feedback (signal_source <<"human_feedback">>, from finish/3 with
%% Opts human => true) is final: a signal finishing later (a device's
%% metrics settling) keeps it. The injected knowledge's effectiveness is
%% counted once per run, when its first final outcome is stored.
-module(learn_deferred).

-include("learn.hrl").

-export([schedule/3, schedule/4, finish/2, finish/3]).

-define(LOOKUP_RETRIES, 10).
-define(HUMAN, <<"human_feedback">>).
-define(LOOKUP_WAIT_MS, 200).

-spec schedule(binary(), non_neg_integer(), fun((#trace{}) -> #outcome{})) -> pid().
schedule(TraceId, DelayMs, EvalFun) ->
    schedule(TraceId, DelayMs, EvalFun, #{}).

%% Opts: on_done => fun((#trace{}) -> any()), called with the stored trace
%% (final outcome) once the store has it, e.g. to start a learn cycle.
-spec schedule(binary(), non_neg_integer(), fun((#trace{}) -> #outcome{}), map()) -> pid().
schedule(TraceId, DelayMs, EvalFun, Opts) ->
    spawn(fun() ->
        receive after DelayMs -> ok end,
        finish(TraceId, EvalFun, Opts)
    end).

%% Evaluate and store now. Returns the final outcome, or {error, Reason}.
-spec finish(binary(), fun((#trace{}) -> #outcome{})) -> #outcome{} | {error, term()}.
finish(TraceId, EvalFun) ->
    finish(TraceId, EvalFun, #{}).

-spec finish(binary(), fun((#trace{}) -> #outcome{}), map()) -> #outcome{} | {error, term()}.
finish(TraceId, EvalFun, Opts) ->
    finish(TraceId, EvalFun, Opts, 3).

%% Tries: a write that found the outcome changed since it was read (another
%% writer came first) is decided again on what is stored now.
finish(TraceId, EvalFun, Opts, Tries) ->
    case whereis(learn_store) of
        undefined ->
            logger:warning("[learn_deferred] no store; trace ~s stays pending", [TraceId]),
            {error, no_store};
        Store ->
            case lookup(Store, TraceId, ?LOOKUP_RETRIES) of
                undefined ->
                    logger:warning("[learn_deferred] trace ~s not found", [TraceId]),
                    {error, not_found};
                #trace{outcome = #outcome{signal_source = ?HUMAN} = Kept} when not is_map_key(human, Opts) ->
                    Kept;
                Trace ->
                    FirstFinal = Trace#trace.outcome =:= undefined orelse learn_signal:is_pending(Trace),
                    Outcome = try EvalFun(Trace)
                              catch E:R ->
                                  #outcome{status = ?OUTCOME_PARTIAL, score = 0.5,
                                           signal_source = <<"deferred">>,
                                           reasoning = iolist_to_binary(
                                               io_lib:format("deferred evaluation failed: ~p:~p", [E, R]))}
                              end,
                    %% a run already analysed, then found wrong with something the
                    %% analysis did not have: judged a success or partial (or
                    %% still waiting) then, or a failure from another source (a
                    %% person's correction carries the right answer), e.g. a
                    %% correction arriving seconds after a learn cycle. Open it
                    %% again, so the next cycle learns from it instead of never.
                    Old = Trace#trace.outcome,
                    New = {Outcome#outcome.status, Outcome#outcome.signal_source},
                    Reopen = Trace#trace.analyzed andalso Outcome#outcome.status =:= ?OUTCOME_FAILURE
                             andalso (FirstFinal orelse {Old#outcome.status, Old#outcome.signal_source} =/= New),
                    Final = Trace#trace{outcome = Outcome, analyzed = Trace#trace.analyzed andalso not Reopen},
                    case learn_store:store_trace_if(Store, Final, Trace#trace.outcome) of
                        ok -> stored(Store, Trace, Final, Outcome, FirstFinal, Opts, TraceId);
                        changed when Tries > 1 -> finish(TraceId, EvalFun, Opts, Tries - 1);
                        changed ->
                            logger:warning("[learn_deferred] trace ~s kept changing; its outcome was not written",
                                           [TraceId]),
                            Outcome
                    end
            end
    end.

%% After a write: effectiveness of what was injected, then on_done.
stored(Store, Trace, Final, Outcome, FirstFinal, Opts, TraceId) ->
                    case maps:get(is_control, Trace#trace.environment, false) orelse not FirstFinal of
                        true  -> ok;
                        false ->
                            Helped = Outcome#outcome.status =:= ?OUTCOME_SUCCESS,
                            [catch learn_store:update_effectiveness(Store, Id, Helped)
                             || Id <- Trace#trace.injected_knowledge]
                    end,
                    case maps:get(on_done, Opts, undefined) of
                        undefined -> ok;
                        Done ->
                            %% store_trace is a cast: wait until the store has it
                            _ = learn_store:get_trace(Store, TraceId),
                            try Done(Final)
                            catch DE:DR -> logger:warning("[learn_deferred] on_done failed: ~p:~p", [DE, DR])
                            end
                    end,
                    Outcome.

%% The signal runs before the engine stores the trace, so a very short delay
%% can arrive first: retry briefly.
lookup(_Store, _Id, 0) -> undefined;
lookup(Store, Id, N) ->
    case learn_store:get_trace(Store, Id) of
        undefined -> receive after ?LOOKUP_WAIT_MS -> ok end, lookup(Store, Id, N - 1);
        Trace     -> Trace
    end.
