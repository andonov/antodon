%% learn_statistical_validator.erl — A/B testing validator
%%
%% Mirrors: agentlearn/validators/statistical.py  class StatisticalValidator
%%
%% Conservative thresholds (mirrors Python):
%%   • ≥5% improvement required
%%   • 0 regressions allowed
%%   • 0.80 confidence (Welch's t-test)
%%   • Minimum 5 eval cases

-module(learn_statistical_validator).
-behaviour(learn_validator).

-include("learn.hrl").

-export([validate/4, welchs_t_test/2]).

%% ---------------------------------------------------------------------------
%% learn_validator callback
%% ---------------------------------------------------------------------------

-spec validate(
    #candidate_fix{},
    [#eval_case{}],
    fun((binary(), [binary()]) -> binary()),
    undefined | fun((#candidate_fix{}) -> boolean())
) -> #validation_result{}.
validate(_Candidate, EvalSet, _AgentRunner, _ApproveCb)
    when length(EvalSet) < ?MIN_EVAL_CASES ->
    logger:warning("Statistical validation: insufficient eval cases (~w < ~w)",
                  [length(EvalSet), ?MIN_EVAL_CASES]),
    #validation_result{passed = false, improvement = 0.0, confidence = 0.0};

validate(Candidate, EvalSet, AgentRunner, _ApproveCb) ->
    T0 = erlang:system_time(millisecond),

    %% Control: run agent WITHOUT the candidate fix
    BaselineScores = run_eval_set(AgentRunner, EvalSet, []),
    %% Treatment: run agent WITH the candidate fix
    TreatmentScores = run_eval_set(AgentRunner, EvalSet,
                                   [Candidate#candidate_fix.fix_id]),

    Details = lists:map(fun({{Case, BScore}, {_, TScore}}) ->
        #eval_case_result{
            task_input      = Case#eval_case.task_input,
            baseline_score  = BScore,
            treatment_score = TScore,
            passed          = TScore > BScore
        }
    end, lists:zip(
        lists:zip(EvalSet, BaselineScores),
        lists:zip(EvalSet, TreatmentScores)
    )),

    Improvement   = avg(TreatmentScores) - avg(BaselineScores),
    Regressions   = length([1 || #eval_case_result{treatment_score = T,
                                                    baseline_score  = B} <- Details,
                                 T < B - 0.01]),
    Confidence    = welchs_t_test(BaselineScores, TreatmentScores),
    Passed        = Improvement   >= ?NOISE_MARGIN
                andalso Regressions =< ?MAX_REGRESSIONS
                andalso Confidence  >= ?MIN_CONFIDENCE,

    logger:info("Validation: improvement=~.3f regressions=~w confidence=~.2f → ~s",
               [Improvement, Regressions, Confidence,
                case Passed of true -> "PASS"; false -> "FAIL" end]),

    #validation_result{
        passed           = Passed,
        improvement      = Improvement,
        regression_count = Regressions,
        confidence       = Confidence,
        details          = Details,
        cost_usd         = 0.0,   %% eagent's models run locally (vLLM, CPU fallback): no bill; duration_ms is the cost
        duration_ms      = erlang:system_time(millisecond) - T0
    }.

%% ---------------------------------------------------------------------------
%% run_eval_set/3 — run agent against every eval case, return scores
%% ---------------------------------------------------------------------------
run_eval_set(AgentRunner, EvalSet, KnowledgeIds) ->
    lists:map(fun(Case) ->
        try
            Output = AgentRunner(Case#eval_case.task_input, KnowledgeIds),
            score_output(Output, Case)
        catch E:R ->
            logger:warning("Eval case failed: ~p:~p", [E, R]),
            0.0
        end
    end, EvalSet).

score_output(Output, #eval_case{scorer = Scorer, expected_output = Expected})
    when is_function(Scorer, 2) ->
    try Scorer(Output, Expected)
    catch _:_ -> 0.0
    end;
score_output(_Output, #eval_case{expected_output = undefined}) ->
    0.5;   %% No expected output and no scorer: neutral
score_output(Output, #eval_case{expected_output = Expected}) ->
    %% Default: normalised edit-distance overlap
    string_overlap(Output, Expected).

string_overlap(A, B) when is_binary(A), is_binary(B) ->
    LA = byte_size(A),
    LB = byte_size(B),
    case {LA, LB} of
        {0, 0} -> 1.0;
        {0, _} -> 0.0;
        {_, 0} -> 0.0;
        _ ->
            %% Jaccard on words (simple approximation)
            WA = ordsets:from_list(binary:split(string:lowercase(A), <<" ">>, [global])),
            WB = ordsets:from_list(binary:split(string:lowercase(B), <<" ">>, [global])),
            Inter = length(ordsets:intersection(WA, WB)),
            Union = length(ordsets:union(WA, WB)),
            case Union of 0 -> 0.0; _ -> Inter / Union end
    end;
string_overlap(_, _) -> 0.0.

%% ---------------------------------------------------------------------------
%% Welch's t-test — mirrors validators/statistical.py _welchs_t_test
%%
%% Returns confidence that B > A (a value in [0.0, 1.0]).
%% ---------------------------------------------------------------------------

-spec welchs_t_test([float()], [float()]) -> float().
welchs_t_test(A, B) when length(A) < 2; length(B) < 2 -> 0.0;
welchs_t_test(A, B) ->
    NA    = length(A),
    NB    = length(B),
    MeanA = avg(A),
    MeanB = avg(B),
    VarA  = variance(A, MeanA),
    VarB  = variance(B, MeanB),

    if VarA == 0 andalso VarB == 0 ->
        if MeanB > MeanA -> 1.0; MeanB =:= MeanA -> 0.5; true -> 0.0 end;
    true ->
        SE = math:sqrt(VarA / NA + VarB / NB),
        if SE =:= 0 ->
            if MeanB > MeanA -> 1.0; true -> 0.0 end;
        true ->
            TStat = (MeanB - MeanA) / SE,
            %% Welch–Satterthwaite df approximation
            TermA = (VarA / NA),
            TermB = (VarB / NB),
            Num   = (TermA + TermB) * (TermA + TermB),
            Denom = TermA * TermA / (NA - 1) + TermB * TermB / (NB - 1),
            DF    = Num / max(Denom, 1.0e-12),
            t_to_confidence(TStat, DF)
        end
    end.

%% Logistic approximation to t-distribution CDF
t_to_confidence(_TStat, DF) when DF =< 0 -> 0.5;
t_to_confidence(TStat, DF) ->
    K = math:sqrt(2 / math:pi()) * (1 + 1 / (4 * max(DF, 1))),
    Conf = 1.0 / (1.0 + math:exp(-K * TStat)),
    min(1.0, max(0.0, Conf)).

%% ---------------------------------------------------------------------------
%% Helpers
%% ---------------------------------------------------------------------------

avg([]) -> 0.0;
avg(Xs) -> lists:sum(Xs) / length(Xs).

variance([], _) -> 0.0;
variance([_], _) -> 0.0;
variance(Xs, Mean) ->
    N = length(Xs),
    SumSq = lists:sum([(X - Mean) * (X - Mean) || X <- Xs]),
    SumSq / (N - 1).
