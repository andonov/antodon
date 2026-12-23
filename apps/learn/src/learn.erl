%% agentlearn.erl — Public API
%%
%% Mirrors: agentlearn/__init__.py + agentlearn/engine.py (public interface)
%%
%% The @engine.trace decorator from Python becomes a higher-order function
%% here.  Two calling styles are supported:
%%
%%   %% Style 1 — wrap a fun, call the wrapper later:
%%   TracedAgent = learn:trace(Engine, fun my_agent/1),
%%   Result      = TracedAgent(TaskInput),
%%
%%   %% Style 2 — wrap with options (mirrors @engine.trace(input_extractor=...)):
%%   Opts = #{auto_inject => true},
%%   TracedAgent = learn:trace(Engine, fun my_agent/1, Opts),
%%
%%   %% Style 3 — one-shot call (useful in pipelines):
%%   Result = learn:trace_call(Engine, fun my_agent/1, [TaskInput]),

-module(learn).

-include("learn.hrl").

%% Type exports for -spec across the codebase
-export_type([
    trace/0, step/0, outcome/0, candidate_fix/0,
    knowledge_item/0, injection_result/0, eval_case/0,
    validation_result/0, learning_report/0, engine_status/0,
    audit_report/0
]).

%% Public API
-export([
    %% Engine lifecycle
    start/0,
    start/1,
    stop/1,

    %% Trace decorator equivalent
    trace/2,
    trace/3,
    trace_call/3,

    %% Runtime knowledge
    get_knowledge/2,
    get_knowledge_full/2,

    %% Learning cycle
    learn/1,
    learn/2,

    %% Knowledge management
    knowledge_list/1,
    knowledge_list/2,
    knowledge_show/2,
    knowledge_approve/2,
    knowledge_reject/2,
    knowledge_pin/2,
    knowledge_unpin/2,
    knowledge_audit/1,

    %% Eval set management
    eval_add/2,
    eval_add/3,
    eval_list/1,
    eval_import_csv/2,

    %% Batch evaluation
    evaluate/2,
    evaluate/3,
    compare_eval_runs/3,

    %% Status & diagnostics
    status/1,
    injection_lift/1,
    blame_analysis/2,

    %% Agent runner registration
    set_agent_runner/2
]).

%% ---------------------------------------------------------------------------
%% Types (re-exported for convenience)
%% ---------------------------------------------------------------------------

-type trace()           :: #trace{}.
-type step()            :: #step{}.
-type outcome()         :: #outcome{}.
-type candidate_fix()   :: #candidate_fix{}.
-type knowledge_item()  :: #knowledge_item{}.
-type injection_result():: #injection_result{}.
-type eval_case()       :: #eval_case{}.
-type validation_result():: #validation_result{}.
-type learning_report() :: #learning_report{}.
-type engine_status()   :: #engine_status{}.
-type audit_report()    :: #audit_report{}.

%% ---------------------------------------------------------------------------
%% Engine lifecycle
%% ---------------------------------------------------------------------------

%% Start with default config; returns engine pid.
-spec start() -> {ok, pid()} | {error, term()}.
start() ->
    start(#engine_config{}).

%% Start with explicit config record.
-spec start(#engine_config{}) -> {ok, pid()} | {error, term()}.
start(Config) ->
    learn_engine:start_link(Config).

-spec stop(pid()) -> ok.
stop(Engine) ->
    gen_server:stop(Engine).

%% ---------------------------------------------------------------------------
%% Trace — the decorator equivalent
%%
%% Returns a fun/1 that, when called, executes the original fun with full
%% tracing (observe → eval → store).  Options map:
%%
%%   auto_inject      => boolean()       default false
%%   input_extractor  => fun(term()) -> binary()
%%   output_extractor => fun(term()) -> binary()
%% ---------------------------------------------------------------------------

-spec trace(pid(), fun()) -> fun().
trace(Engine, Fun) ->
    trace(Engine, Fun, #{}).

-spec trace(pid(), fun(), map()) -> fun().
trace(Engine, Fun, Opts) ->
    fun(Input) ->
        trace_call(Engine, Fun, [Input], Opts)
    end.

%% One-shot trace call — mirrors engine.run/3 in Python.
-spec trace_call(pid(), fun(), list()) -> term().
trace_call(Engine, Fun, Args) ->
    trace_call(Engine, Fun, Args, #{}).

trace_call(Engine, Fun, Args, Opts) ->
    learn_engine:trace_call(Engine, Fun, Args, Opts).

%% ---------------------------------------------------------------------------
%% Runtime knowledge injection
%% ---------------------------------------------------------------------------

-spec get_knowledge(pid(), binary()) -> binary().
get_knowledge(Engine, TaskInput) ->
    %% Engine now returns {Text, InjectionResult} — we expose only Text
    %% for backward compatibility. Internal callers use get_knowledge_full/2.
    {Text, _} = learn_engine:get_knowledge(Engine, TaskInput),
    Text.

%% Full return — used by bridges to get the injection result atomically.
-spec get_knowledge_full(pid(), binary()) -> {binary(), #injection_result{}}.
get_knowledge_full(Engine, TaskInput) ->
    learn_engine:get_knowledge(Engine, TaskInput).

%% ---------------------------------------------------------------------------
%% Learning cycle
%% ---------------------------------------------------------------------------

-spec learn(pid()) -> #learning_report{}.
learn(Engine) ->
    learn(Engine, 10).

-spec learn(pid(), pos_integer()) -> #learning_report{}.
learn(Engine, MaxFixes) ->
    learn_engine:learn(Engine, MaxFixes).

%% ---------------------------------------------------------------------------
%% Knowledge management
%% ---------------------------------------------------------------------------

-spec knowledge_list(pid()) -> [#knowledge_item{}].
knowledge_list(Engine) ->
    knowledge_list(Engine, undefined).

-spec knowledge_list(pid(), undefined | binary()) -> [#knowledge_item{}].
knowledge_list(Engine, Status) ->
    learn_engine:knowledge_list(Engine, Status).

-spec knowledge_show(pid(), binary()) -> undefined | #knowledge_item{}.
knowledge_show(Engine, ItemId) ->
    learn_engine:knowledge_show(Engine, ItemId).

-spec knowledge_approve(pid(), binary()) -> undefined | #knowledge_item{}.
knowledge_approve(Engine, ItemId) ->
    learn_engine:knowledge_approve(Engine, ItemId).

-spec knowledge_reject(pid(), binary()) -> undefined | #knowledge_item{}.
knowledge_reject(Engine, ItemId) ->
    learn_engine:knowledge_reject(Engine, ItemId).

-spec knowledge_pin(pid(), binary()) -> undefined | #knowledge_item{}.
knowledge_pin(Engine, ItemId) ->
    learn_engine:knowledge_pin(Engine, ItemId).

-spec knowledge_unpin(pid(), binary()) -> undefined | #knowledge_item{}.
knowledge_unpin(Engine, ItemId) ->
    learn_engine:knowledge_unpin(Engine, ItemId).

-spec knowledge_audit(pid()) -> #audit_report{}.
knowledge_audit(Engine) ->
    learn_engine:knowledge_audit(Engine).

%% ---------------------------------------------------------------------------
%% Eval set management
%% ---------------------------------------------------------------------------

-spec eval_add(pid(), binary()) -> #eval_case{}.
eval_add(Engine, TaskInput) ->
    eval_add(Engine, TaskInput, #{}).

-spec eval_add(pid(), binary(), map()) -> #eval_case{}.
eval_add(Engine, TaskInput, Opts) ->
    learn_engine:eval_add(Engine, TaskInput, Opts).

-spec eval_list(pid()) -> [#eval_case{}].
eval_list(Engine) ->
    learn_engine:eval_list(Engine).

-spec eval_import_csv(pid(), file:filename()) -> non_neg_integer().
eval_import_csv(Engine, Path) ->
    learn_engine:eval_import_csv(Engine, Path).

%% ---------------------------------------------------------------------------
%% Batch evaluation
%% ---------------------------------------------------------------------------

-spec evaluate(pid(), fun((binary()) -> binary())) -> #eval_run_report{}.
evaluate(Engine, AgentFun) ->
    evaluate(Engine, AgentFun, #{}).

-spec evaluate(pid(), fun((binary()) -> binary()), map()) -> #eval_run_report{}.
evaluate(Engine, AgentFun, Opts) ->
    learn_engine:evaluate(Engine, AgentFun, Opts).

-spec compare_eval_runs(pid(), binary(), binary()) -> #eval_comparison{}.
compare_eval_runs(Engine, BaselineId, TreatmentId) ->
    learn_engine:compare_eval_runs(Engine, BaselineId, TreatmentId).

%% ---------------------------------------------------------------------------
%% Status & diagnostics
%% ---------------------------------------------------------------------------

-spec status(pid()) -> #engine_status{}.
status(Engine) ->
    learn_engine:status(Engine).

-spec injection_lift(pid()) -> #lift_report{}.
injection_lift(Engine) ->
    learn_engine:injection_lift(Engine).

-spec blame_analysis(pid(), binary()) -> #blame_report{}.
blame_analysis(Engine, TraceId) ->
    learn_engine:blame_analysis(Engine, TraceId).

-spec set_agent_runner(pid(), fun()) -> ok.
set_agent_runner(Engine, RunnerFun) ->
    learn_engine:set_agent_runner(Engine, RunnerFun).
