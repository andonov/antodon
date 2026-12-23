%% agentlearn.hrl — All shared records and types
%% Mirrors: agentlearn/models.py (Pydantic models → Erlang records)

-ifndef(AGENTLEARN_HRL).
-define(AGENTLEARN_HRL, true).

%% ---------------------------------------------------------------------------
%% Enums (atoms)
%% ---------------------------------------------------------------------------

%% StepType
-define(STEP_LLM_CALL,   llm_call).
-define(STEP_TOOL_USE,   tool_use).
-define(STEP_ROUTING,    routing).
-define(STEP_OUTPUT,     output).
-define(STEP_ERROR,      error).

%% OutcomeStatus
-define(OUTCOME_SUCCESS, success).
-define(OUTCOME_FAILURE, failure).
-define(OUTCOME_PARTIAL, partial).

%% FixType
-define(FIX_SKILL,          skill).
-define(FIX_CHECKLIST,      checklist).
-define(FIX_ROUTING_RULE,   routing_rule).
-define(FIX_ANTI_PATTERN,   anti_pattern).
-define(FIX_CODE_TEMPLATE,  code_template).

%% KnowledgeStatus
-define(KS_CANDIDATE,  candidate).
-define(KS_VALIDATED,  validated).
-define(KS_ACTIVE,     active).
-define(KS_DEPRECATED, deprecated).
-define(KS_ARCHIVED,   archived).

%% ---------------------------------------------------------------------------
%% Core Records
%% ---------------------------------------------------------------------------

-record(step, {
    step_id         :: binary(),
    step_type       :: llm_call | tool_use | routing | output | error,
    input_context   :: binary(),
    decision        :: binary(),
    result          :: binary(),
    timestamp       :: integer(),   %% erlang:system_time(millisecond)
    metadata = #{}  :: map()
}).

-record(outcome, {
    status                      :: success | failure | partial,
    score           = undefined :: undefined | float(),
    signal_source   = <<"llm_judge">> :: binary(),
    reasoning       = undefined :: undefined | binary(),
    criteria        = undefined :: undefined | [binary()]
}).

-record(trace, {
    trace_id            :: binary(),
    agent_id            = <<"default">> :: binary(),
    parent_trace_id     = undefined :: undefined | binary(),
    task_input          :: binary(),
    final_output        = undefined :: undefined | binary(),
    outcome             = undefined :: undefined | #outcome{},
    steps               = [] :: [#step{}],
    injected_knowledge  = [] :: [binary()],
    environment         = #{} :: map(),
    created_at          :: integer(),   %% erlang:system_time(millisecond)
    cost_usd            = 0.0 :: float(),
    analyzed            = false :: boolean()
}).

-record(candidate_fix, {
    fix_id              :: binary(),
    fix_type            :: skill | checklist | routing_rule | anti_pattern | code_template,
    content             :: binary(),
    applies_when        :: binary(),
    source_trace_ids    = [] :: [binary()],
    confidence          = 0.0 :: float(),
    reasoning           = <<>> :: binary(),
    created_at          :: integer()
}).

-record(knowledge_item, {
    item_id                     :: binary(),
    fix_type                    :: skill | checklist | routing_rule | anti_pattern | code_template,
    content                     :: binary(),
    applies_when                :: binary(),
    tags                        = [] :: [binary()],
    priority                    = normal :: pinned | normal,
    source_trace_ids            = [] :: [binary()],
    analyzer_id                 = <<>> :: binary(),
    created_at                  :: integer(),
    validation_improvement      = undefined :: undefined | float(),
    validation_regressions      = 0 :: non_neg_integer(),
    status                      = candidate :: candidate | validated | active | deprecated | archived,
    times_injected              = 0 :: non_neg_integer(),
    times_helped                = 0 :: non_neg_integer(),
    effectiveness_rate          = 0.0 :: float(),
    last_injected_at            = undefined :: undefined | integer(),
    last_validated_at           = undefined :: undefined | integer()
}).

-record(injection_result, {
    system_prompt_additions = <<>> :: binary(),
    items_injected          = [] :: [binary()]
}).

-record(eval_case, {
    eval_id             :: binary(),
    task_input          :: binary(),
    expected_output     = undefined :: undefined | binary(),
    judge_prompt        = undefined :: undefined | binary(),
    tags                = [] :: [binary()],
    source              = <<"auto">> :: binary(),
    scorer              = undefined :: undefined | fun((binary(), binary()) -> float()),
    created_at          :: integer()
}).

-record(eval_case_result, {
    task_input          :: binary(),
    baseline_score      :: float(),
    treatment_score     :: float(),
    passed              :: boolean()
}).

-record(validation_result, {
    passed              :: boolean(),
    improvement         = 0.0 :: float(),
    regression_count    = 0 :: non_neg_integer(),
    confidence          = 0.0 :: float(),
    details             = [] :: [#eval_case_result{}],
    cost_usd            = 0.0 :: float(),
    duration_ms         = 0 :: non_neg_integer()
}).

-record(eval_result, {
    eval_id             :: binary(),
    task_input          :: binary(),
    expected_output     = undefined :: undefined | binary(),
    agent_output        = <<>> :: binary(),
    score               = 0.0 :: float(),
    passed              = false :: boolean(),
    tags                = [] :: [binary()],
    duration_ms         = 0 :: non_neg_integer(),
    error               = undefined :: undefined | binary()
}).

-record(eval_run_report, {
    run_id              :: binary(),
    name                = <<>> :: binary(),
    created_at          :: integer(),
    total_cases         = 0 :: non_neg_integer(),
    passed              = 0 :: non_neg_integer(),
    failed              = 0 :: non_neg_integer(),
    errored             = 0 :: non_neg_integer(),
    accuracy            = 0.0 :: float(),
    avg_score           = 0.0 :: float(),
    min_score           = 0.0 :: float(),
    max_score           = 0.0 :: float(),
    duration_ms         = 0 :: non_neg_integer(),
    tag_stats           = #{} :: map(),
    results             = [] :: [#eval_result{}],
    pass_threshold      = 0.7 :: float(),
    signal_source       = <<>> :: binary()
}).

-record(eval_comparison, {
    baseline_run_id     :: binary(),
    treatment_run_id    :: binary(),
    baseline_accuracy   = 0.0 :: float(),
    treatment_accuracy  = 0.0 :: float(),
    accuracy_delta      = 0.0 :: float(),
    baseline_avg_score  = 0.0 :: float(),
    treatment_avg_score = 0.0 :: float(),
    score_delta         = 0.0 :: float(),
    regressions         = [] :: [map()],
    improvements        = [] :: [map()]
}).

%% ---------------------------------------------------------------------------
%% Recursive learning records
%% ---------------------------------------------------------------------------

%% A single decomposed work unit
%% ---------------------------------------------------------------------------
%% Convergent solver records  (Mandelbrot-inspired iterative refinement)
%% ---------------------------------------------------------------------------

%% One pass of the refinement loop (analogous to one Mandelbrot iteration)
-record(iteration, {
    n           :: pos_integer(),   %% iteration number (1-based)
    output      :: binary(),        %% z_n — current solution state
    score       :: float(),         %% |z_n| — quality measurement
    delta       = 0.0 :: float(),  %% score_n - score_{n-1}  (gradient)
    direction   :: binary(),        %% refinement instruction derived from delta
    duration_ms = 0 :: non_neg_integer()
}).

%% Result of a full convergent run
-record(convergent_result, {
    goal         :: binary(),
    final_output :: binary(),
    final_score  :: float(),
    iterations   = [] :: [#iteration{}],
    converged    :: boolean(),
    stop_reason  :: succeeded | converged | max_iter | decomposed,
    total_ms     = 0 :: non_neg_integer()
}).

-record(subtask, {
    id              :: binary(),
    description     :: binary(),
    depends_on      = [] :: [binary()],     %% other subtask ids
    needs_planning  = false :: boolean(),   %% recurse into this subtask?
    agent_hint      = undefined :: undefined | binary()  %% specialist hint
}).

%% Result of executing one subtask
-record(subtask_result, {
    subtask_id  :: binary(),
    description :: binary(),
    output      :: binary(),
    success     :: boolean(),
    score       = 0.5 :: float(),
    trace_id    = undefined :: undefined | binary(),
    duration_ms = 0 :: non_neg_integer(),
    error       = undefined :: undefined | binary()
}).

%% A decomposed plan for a goal
-record(plan, {
    goal      :: binary(),
    subtasks  = [] :: [#subtask{}],
    strategy  = sequential :: sequential | parallel,
    reasoning = <<>> :: binary()
}).

%% Observer's evaluation of whether the goal was met
-record(observation, {
    goal_achieved   :: boolean(),
    confidence      = 0.0 :: float(),
    feedback        :: binary(),     %% what's missing / what went wrong
    missing_steps   = [] :: [binary()]
}).

%% Complete result of one recursive run
-record(recursive_result, {
    goal            :: binary(),
    final_output    :: binary(),
    depth_used      = 0 :: non_neg_integer(),
    attempts        = 0 :: non_neg_integer(),
    success         :: boolean(),
    score           = 0.0 :: float(),
    subtask_results = [] :: [#subtask_result{}],
    trace_ids       = [] :: [binary()],
    duration_ms     = 0 :: non_neg_integer()
}).

%% Execution context passed through each recursion level
-record(exec_ctx, {
    goal        :: binary(),
    depth       = 0 :: non_neg_integer(),
    history     = [] :: [map()],          %% [{goal, results, feedback}]
    parent_trace_id = undefined :: undefined | binary()
}).

%% Configuration for the recursive agent
-record(rec_config, {
    engine             :: pid(),
    max_depth          = 3 :: pos_integer(),
    strategy           = auto :: auto | sequential | parallel,
    subtask_timeout_ms = 120_000 :: pos_integer()
}).

-record(learning_report, {
    traces_analyzed         = 0 :: non_neg_integer(),
    candidates_generated    = 0 :: non_neg_integer(),
    candidates_validated    = 0 :: non_neg_integer(),
    candidates_promoted     = 0 :: non_neg_integer(),
    %% validated, but the store could not write them yet (they stay in memory, and the
    %% store tries again): not counted as promoted until kept
    candidates_unsaved      = 0 :: non_neg_integer(),
    candidates_rejected     = 0 :: non_neg_integer(),
    knowledge_deprecated    = 0 :: non_neg_integer(),
    total_cost_usd          = 0.0 :: float(),
    duration_ms             = 0 :: non_neg_integer(),
    details                 = [] :: [map()]
}).

-record(engine_status, {
    knowledge_active        = 0 :: non_neg_integer(),
    knowledge_candidate     = 0 :: non_neg_integer(),
    knowledge_deprecated    = 0 :: non_neg_integer(),
    knowledge_total         = 0 :: non_neg_integer(),
    traces_total            = 0 :: non_neg_integer(),
    traces_success          = 0 :: non_neg_integer(),
    traces_failure          = 0 :: non_neg_integer(),
    traces_partial          = 0 :: non_neg_integer(),
    traces_unanalyzed       = 0 :: non_neg_integer(),
    eval_cases              = 0 :: non_neg_integer(),
    avg_effectiveness       = 0.0 :: float(),
    baseline_accuracy       = undefined :: undefined | float(),
    current_accuracy        = undefined :: undefined | float(),
    improvement             = undefined :: undefined | float(),
    next_milestones         = [] :: [binary()]
}).

-record(audit_report, {
    declining_effectiveness = [] :: [map()],
    never_injected          = [] :: [binary()],
    insufficient_data       = [] :: [binary()],
    total_active            = 0 :: non_neg_integer(),
    avg_effectiveness       = 0.0 :: float()
}).

-record(lift_report, {
    treatment_avg           = 0.0 :: float(),
    control_avg             = 0.0 :: float(),
    lift                    = 0.0 :: float(),
    significant             = false :: boolean(),
    treatment_count         = 0 :: non_neg_integer(),
    control_count           = 0 :: non_neg_integer(),
    recommendation          = <<>> :: binary()
}).

-record(blame_report, {
    trace_id                :: binary(),
    candidates              = [] :: [map()],
    recommendation          = <<>> :: binary()
}).

%% ---------------------------------------------------------------------------
%% Engine Configuration Record
%% ---------------------------------------------------------------------------

-record(engine_config, {
    name                        = learn_engine :: atom(),

    %% ── vLLM chat endpoint ───────────────────────────────────────────────
    model                       = <<"meta-llama/Llama-3.1-8B-Instruct">> :: binary(),
    vllm_base_url               = <<"http://localhost:8000/v1">> :: binary(),
    vllm_api_key                = <<"none">> :: binary(),

    %% ── Plugin modules ───────────────────────────────────────────────────
    tracer_mod                  = learn_generic_llm_tracer :: module(),
    analyzer_mod                = learn_vllm_analyzer :: module(),
    validator_mod               = learn_statistical_validator :: module(),
    signal_mod                  = learn_vllm_judge :: module(),
    injector_mod                = learn_kstore_injector :: module(),

    %% ── Learning behaviour ───────────────────────────────────────────────
    require_human_approval      = false :: boolean(),
    injection_enabled           = true :: boolean(),
    control_percentage          = 0.0 :: float(),
    learning_budget_per_day     = undefined :: undefined | float(),
    approval_callback           = undefined :: undefined | fun((#candidate_fix{}) -> boolean()),
    agent_runner                = undefined :: undefined | fun((binary(), [binary()]) -> binary())
}).

%% ---------------------------------------------------------------------------
%% Macros
%% ---------------------------------------------------------------------------

%% Auto-deprecation thresholds (mirrors engine.py constants)
-define(DEPRECATION_THRESHOLD,          0.3).
-define(MIN_INJECTIONS_FOR_JUDGMENT,    10).
-define(QUICK_WIN_EVAL_THRESHOLD,       5).

%% Statistical validator thresholds
-define(NOISE_MARGIN,                   0.05).
-define(MAX_REGRESSIONS,               0).
-define(MIN_CONFIDENCE,                 0.8).
-define(MIN_EVAL_CASES,                5).

%% Embedding dimension (text-embedding-3-small)
-define(EMBEDDING_DIM, 1536).

-endif. %% AGENTLEARN_HRL
