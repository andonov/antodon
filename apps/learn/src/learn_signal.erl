%% learn_signal.erl — OutcomeSignal behaviour
%%
%% Mirrors: agentlearn/signals/base.py  (Python Protocol)
%%
%% A signal evaluates a completed trace and returns an #outcome{}.
%%
%% Deferred signals: when the real outcome is only known later (e.g. a
%% device's metrics after an agent acted), evaluate/1 returns pending(Source)
%% and schedules the real evaluation with learn_deferred. While a trace
%% is pending the engine does not update knowledge effectiveness and the
%% learn cycle skips it.

-module(learn_signal).

-include("learn.hrl").

-export([is_signal/1, pending/1, is_pending/1]).

-callback evaluate(
    Trace :: learn:trace()
) -> learn:outcome().

-define(PENDING_SUFFIX, <<":pending">>).

-spec is_signal(module()) -> boolean().
is_signal(Mod) ->
    Exports = Mod:module_info(exports),
    lists:member({evaluate, 1}, Exports).

%% Placeholder outcome for a trace whose real outcome comes later.
-spec pending(binary()) -> #outcome{}.
pending(Source) when is_binary(Source) ->
    #outcome{status = ?OUTCOME_PARTIAL, score = 0.5,
             signal_source = <<Source/binary, ?PENDING_SUFFIX/binary>>,
             reasoning = <<"outcome pending: evaluated after a settle period">>}.

-spec is_pending(#outcome{} | #trace{} | undefined) -> boolean().
is_pending(#trace{outcome = O}) ->
    is_pending(O);
is_pending(#outcome{signal_source = S}) when is_binary(S), byte_size(S) >= 8 ->
    binary:part(S, byte_size(S) - 8, 8) =:= ?PENDING_SUFFIX;
is_pending(_) ->
    false.
