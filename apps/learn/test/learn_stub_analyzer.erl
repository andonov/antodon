-module(learn_stub_analyzer).
-behaviour(learn_analyzer).
-include("learn.hrl").
-export([analyze_single/1, analyze_batch/1]).

analyze_single(_) -> [stub_fix()].
analyze_batch([]) -> [];
analyze_batch(_)  -> [stub_fix()].

stub_fix() ->
    #candidate_fix{
        fix_id           = learn_utils:new_id(),
        fix_type         = skill,
        content          = <<"Stub rule: always double-check your work">>,
        applies_when     = <<"any task involving verification">>,
        confidence       = 0.8,
        reasoning        = <<"Stub reasoning">>,
        source_trace_ids = [],
        created_at       = erlang:system_time(millisecond)
    }.
