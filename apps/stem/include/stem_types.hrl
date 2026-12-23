%% stem_types.hrl — shared record and type definitions

%% ── Perception ────────────────────────────────────────────────────────────
-record(perception_result, {
    intent              :: binary(),
    complexity          :: simple | medium | complex,
    urgency             :: low | medium | high,
    domain              :: binary() | undefined,
    entities            :: [map()],
    sentiment           :: positive | neutral | negative,
    ambiguity_score     :: float(),
    requires_clarification :: boolean(),
    detected_language   :: binary(),
    context             :: map(),
    caller_style        :: map()
}).

%% ── Reasoning ─────────────────────────────────────────────────────────────
-record(reasoning_step, {
    step_id    :: non_neg_integer(),
    thought    :: binary(),
    action     :: binary() | undefined,
    observation :: binary() | undefined,
    confidence :: float()
}).

-record(reasoning_result, {
    conclusion           :: binary(),
    confidence           :: float(),
    strategy             :: chain_of_thought | react | reflexion | internal_debate,
    steps                :: [#reasoning_step{}],
    evidence             :: [binary()],
    alt_conclusions      :: [binary()],
    trace                :: [binary()]
}).

%% ── Planning ──────────────────────────────────────────────────────────────
-record(plan_step, {
    step_id             :: non_neg_integer(),
    action_type         :: tool_call | reasoning | memory_lookup | response,
    description         :: binary(),
    tool_name           :: binary() | undefined,
    tool_args           :: map(),
    depends_on          :: [non_neg_integer()],
    fallback            :: binary() | undefined,
    confidence          :: float()
}).

-record(execution_plan, {
    goal                :: binary(),
    steps               :: [#plan_step{}],
    total_confidence    :: float(),
    parallel_groups     :: [[non_neg_integer()]],
    rollback_strategy   :: binary() | undefined,
    estimated_cost_usd  :: float() | undefined
}).

%% ── Execution ─────────────────────────────────────────────────────────────
-record(step_result, {
    step_id      :: non_neg_integer(),
    success      :: boolean(),
    data         :: term(),
    error        :: binary() | undefined,
    duration_ms  :: non_neg_integer()
}).

-record(execution_result, {
    success      :: boolean(),
    step_results :: [#step_result{}],
    final_result :: term()
}).

%% ── Skill ─────────────────────────────────────────────────────────────────
-record(skill, {
    id              :: binary(),
    name            :: binary(),
    intent_pattern  :: binary(),
    domain          :: binary(),
    maturity        :: progenitor | committed | mature,
    activation_count :: non_neg_integer(),
    success_count   :: non_neg_integer(),
    source          :: crystallized | plugin,
    created_at      :: integer(),
    updated_at      :: integer(),
    plan_template   :: #execution_plan{} | undefined
}).

%% ── Memory ────────────────────────────────────────────────────────────────
-record(episode, {
    id          :: binary(),
    task_id     :: binary(),
    timestamp   :: integer(),
    message     :: binary(),
    response    :: binary(),
    intent      :: binary(),
    complexity  :: atom(),
    success     :: boolean(),
    duration_ms :: non_neg_integer()
}).

-record(knowledge_triple, {
    id        :: binary(),
    subject   :: binary(),
    predicate :: binary(),
    object    :: binary(),
    confidence :: float(),
    source    :: binary()
}).

%% ── Agent Message ─────────────────────────────────────────────────────────
-record(agent_message, {
    role     :: user | assistant | system,
    content  :: binary(),
    metadata :: map()
}).

-record(agent_response, {
    task_id     :: binary(),
    content     :: binary(),
    success     :: boolean(),
    reasoning   :: #reasoning_result{} | undefined,
    plan        :: #execution_plan{} | undefined,
    duration_ms :: non_neg_integer(),
    phase_trace :: [map()]
}).

%% ── MCP ───────────────────────────────────────────────────────────────────
-record(mcp_tool, {
    name        :: binary(),
    description :: binary(),
    server_name :: binary(),
    input_schema :: map()
}).

-record(mcp_server, {
    name      :: binary(),
    transport :: stdio | sse,
    command   :: string() | undefined,
    url       :: binary() | undefined,
    pid       :: pid() | undefined,
    tools     :: [#mcp_tool{}],
    status    :: connecting | connected | disconnected | error
}).
