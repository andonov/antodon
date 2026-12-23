%% learn_human_validator.erl — Human-in-loop approval
%%
%% Mirrors: agentlearn/validators/human_validator.py  class HumanInLoopValidator
%%
%% When no approval_callback is provided, falls back to the statistical
%% validator if >=5 eval cases exist, otherwise auto-approves (quick-win).

-module(learn_human_validator).
-behaviour(learn_validator).

-include("learn.hrl").

-export([validate/4]).

-spec validate(
    #candidate_fix{},
    [#eval_case{}],
    fun((binary(), [binary()]) -> binary()),
    undefined | fun((#candidate_fix{}) -> boolean())
) -> #validation_result{}.
validate(Candidate, EvalSet, AgentRunner, ApprovalCallback) ->
    HasEvalSet  = length(EvalSet) >= ?MIN_EVAL_CASES,
    HasCallback = ApprovalCallback =/= undefined,

    if HasEvalSet ->
        %% Prefer statistical validation when we have eval cases
        learn_statistical_validator:validate(
            Candidate, EvalSet, AgentRunner, ApprovalCallback);

    HasCallback ->
        %% Delegate to the provided callback (programmatic human approval)
        Approved = ApprovalCallback(Candidate),
        #validation_result{
            passed     = Approved,
            improvement= 0.0,
            confidence = 1.0   %% human decision = full confidence
        };

    true ->
        %% No eval set and no callback (the node is headless): auto-approve
        logger:info("[learn] auto-approved a ~s fix (confidence ~.2f), no eval set or approver yet",
                    [Candidate#candidate_fix.fix_type, float(Candidate#candidate_fix.confidence)]),
        #validation_result{
            passed     = true,
            improvement= 0.0,
            confidence = Candidate#candidate_fix.confidence
        }
    end.
