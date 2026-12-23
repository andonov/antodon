%% learn_tracer.erl — Tracer behaviour
%%
%% Mirrors: agentlearn/tracers/base.py  (Python Protocol)
%%
%% All tracer implementations must export these three callbacks.
%% The Engine calls them in order:
%%   1. start_trace/3   — begin observing (engine generates and passes TraceId)
%%   2. record_step/2   — record a single step inside the run
%%   3. end_trace/3     — finalise; returns the complete #trace{}
%%
%% Design note: the engine generates TraceId (used as the ETS key for in-flight
%% state). The tracer receives it rather than minting its own, so the two
%% subsystems always agree on identity without an extra round-trip.

-module(learn_tracer).
-export([is_tracer/1]).

-callback start_trace(
    TraceId   :: binary(),
    TaskInput :: binary(),
    Metadata  :: map()
) -> ok.

-callback record_step(
    TraceId :: binary(),
    Step    :: learn:step()
) -> ok.

-callback end_trace(
    TraceId     :: binary(),
    Outcome     :: learn:outcome(),
    FinalOutput :: binary()
) -> learn:trace().

%% Convenience: validate that a module implements the behaviour.
-spec is_tracer(module()) -> boolean().
is_tracer(Mod) ->
    Exports = Mod:module_info(exports),
    lists:all(fun(FA) -> lists:member(FA, Exports) end, [
        {start_trace,  3},
        {record_step,  2},
        {end_trace,    3}
    ]).
