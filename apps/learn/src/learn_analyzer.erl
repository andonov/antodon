%% learn_analyzer.erl — Analyzer behaviour
%%
%% Mirrors: agentlearn/analyzers/base.py  (Python Protocol)
%%
%% An analyzer reads one or many traces and returns candidate fixes.

-module(learn_analyzer).
-export([is_analyzer/1]).

-callback analyze_single(
    Trace :: learn:trace()
) -> [learn:candidate_fix()].

-callback analyze_batch(
    Traces :: [learn:trace()]
) -> [learn:candidate_fix()].

-spec is_analyzer(module()) -> boolean().
is_analyzer(Mod) ->
    Exports = Mod:module_info(exports),
    lists:all(fun(FA) -> lists:member(FA, Exports) end, [
        {analyze_single, 1},
        {analyze_batch,  1}
    ]).
