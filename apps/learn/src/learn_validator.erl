%% learn_validator.erl — Validator behaviour
%%
%% Mirrors: agentlearn/validators/base.py  (Python Protocol)

-module(learn_validator).
-export([is_validator/1]).

-callback validate(
    Candidate        :: learn:candidate_fix(),
    EvalSet          :: [learn:eval_case()],
    AgentRunner      :: fun((binary(), [binary()]) -> binary()),
    ApprovalCallback :: undefined | fun((learn:candidate_fix()) -> boolean())
) -> learn:validation_result().

-spec is_validator(module()) -> boolean().
is_validator(Mod) ->
    Exports = Mod:module_info(exports),
    lists:member({validate, 4}, Exports).
