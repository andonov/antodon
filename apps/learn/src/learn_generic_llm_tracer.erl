%% learn_generic_llm_tracer.erl — Default tracer implementation
%%
%% Mirrors: agentlearn/tracers/generic_llm.py  class GenericLLMTracer
%%
%% Keeps in-flight trace state in a process-dictionary keyed by TraceId.
%% This module does NOT use a gen_server; it is called directly from the
%% engine's trace_call/4, which may run in any caller process.  Each
%% process that calls start_trace/3 owns its own trace state in its
%% process dictionary — safe for concurrent multi-agent scenarios.

-module(learn_generic_llm_tracer).
-behaviour(learn_tracer).

-include("learn.hrl").

-export([start_trace/3, record_step/2, end_trace/3]).

%% Process-dictionary key for in-flight traces
-define(TRACE_KEY(Id), {learn_trace, Id}).

%% ---------------------------------------------------------------------------
%% learn_tracer callbacks
%% ---------------------------------------------------------------------------

-spec start_trace(binary(), binary(), map()) -> ok.
start_trace(TraceId, TaskInput, Metadata) ->
    Entry = #{
        task_input => TaskInput,
        steps      => [],
        metadata   => Metadata,
        started_at => erlang:system_time(millisecond)
    },
    put(?TRACE_KEY(TraceId), Entry),
    ok.

-spec record_step(binary(), #step{}) -> ok.
record_step(TraceId, Step) ->
    case get(?TRACE_KEY(TraceId)) of
        undefined ->
            logger:warning("record_step: unknown trace ~s", [TraceId]);
        Entry ->
            Steps = maps:get(steps, Entry, []),
            put(?TRACE_KEY(TraceId), Entry#{steps => Steps ++ [Step]})
    end,
    ok.

-spec end_trace(binary(), #outcome{}, binary()) -> #trace{}.
end_trace(TraceId, Outcome, FinalOutput) ->
    Entry = case erase(?TRACE_KEY(TraceId)) of
        undefined ->
            logger:warning("end_trace: unknown trace ~s — building minimal trace", [TraceId]),
            #{task_input => <<>>, steps => [], metadata => #{}, started_at => 0};
        E -> E
    end,
    #trace{
        trace_id     = TraceId,
        task_input   = maps:get(task_input, Entry, <<>>),
        final_output = FinalOutput,
        outcome      = Outcome,
        steps        = maps:get(steps, Entry, []),
        environment  = maps:get(metadata, Entry, #{}),
        created_at   = maps:get(started_at, Entry, erlang:system_time(millisecond))
    }.
