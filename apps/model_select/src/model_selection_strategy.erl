%% model_selection_strategy.erl
%%
%% Central model selection engine.
%%
%% Selection pipeline:
%%   1. task_classifier   task_type()
%%   2. hardware_detector  available VRAM
%%   3. local_model_registry  candidate models that fit HW + task
%%   4. local_runtime_manager  which runtimes are alive
%%   5. Scoring (capability, load, perf history, tool-calling requirement)
%%   6. Return #{model, base_url, api_key, runtime, task_type}
%%
%% Falls back to configured cloud model (from sys.config) when no local
%% runtime is alive or no model fits the hardware.
-module(model_selection_strategy).
-include("local_runtime.hrl").
-behaviour(gen_server).

-include_lib("agents/include/agent_logging.hrl").

-export([
    start_link/0,
    %% Core selection
    select/1,
    select/2,
    %% Convenience wrappers kept for backward compat with agent_instance
    select_model_for_agent/2,
    select_model_for_task/3,
    %% Statistics / tuning
    register_model_usage/2,
    update_model_performance/3,
    get_model_statistics/0,
    get_model_recommendations/1,
    balance_model_load/0,
    %% Runtime management pass-throughs
    set_strategy/1,
    prefer_local/1
]).

-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-define(SERVER, ?MODULE).

%%=============================================================================
%% Record definitions
%%=============================================================================

-record(model_stats, {
    usage_count          = 0   :: integer(),
    active_agents        = 0   :: integer(),
    total_requests       = 0   :: integer(),
    failed_requests      = 0   :: integer(),
    avg_response_ms      = 0.0 :: float(),
    success_rate         = 1.0 :: float(),
    performance_score    = 1.0 :: float()
}).

%% strategy() controls the tie-breaking scorer
-type strategy() :: balanced | performance | cost | local_first | cloud_first.

-record(state, {
    strategy         = balanced :: strategy(),
    prefer_local     = true     :: boolean(),   %% try local runtimes first
    model_stats      = #{}      :: #{binary() => #model_stats{}},
    agent_models     = #{}      :: #{pid()    => binary()},
    %% Cloud fallback model (used when no local runtime is alive)
    cloud_model      = <<"gpt-4.1-mini">> :: binary()
}).

%%=============================================================================
%% Public API
%%=============================================================================

start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

%%-----------------------------------------------------------------------------
%% select/1 - main entry point.
%%
%% Opts can contain:
%%   task      => atom()       explicit task type override
%%   prompt    => binary()     used for auto-classification
%%   need_tools => boolean()   require tool_calling = true
%%   max_vram  => integer()    hard VRAM cap override (MiB)
%%   strategy  => Strategy     per-call strategy override
%%
%% Returns:
%%   {ok, #{model, base_url, api_key, runtime, task_type, source}}
%%   source = local | cloud
%%
-spec select(map()) ->
    {ok, map()} | {error, term()}.
select(Opts) ->
    gen_server:call(?SERVER, {select, Opts}).

-spec select(binary() | string(), map()) ->
    {ok, map()} | {error, term()}.
select(Prompt, Opts) ->
    select(Opts#{prompt => ensure_binary(Prompt)}).

%%-----------------------------------------------------------------------------
%% Backward-compatible wrappers
%%-----------------------------------------------------------------------------

select_model_for_agent(AgentType, Config) ->
    Prompt = maps:get(system_prompt, Config, <<>>),
    Opts   = #{task => AgentType, prompt => Prompt,
               need_tools => maps:get(tools, Config, []) =/= []},
    case select(Opts) of
        {ok, #{model := M}} -> {ok, M};
        Err                 -> Err
    end.

select_model_for_task(TaskType, Requirements, _AgentId) ->
    Opts = #{task       => TaskType,
             need_tools => maps:get(need_tools, Requirements, false)},
    case select(Opts) of
        {ok, #{model := M} = R} -> {ok, M, R};
        Err                     -> Err
    end.

register_model_usage(AgentPid, Model) ->
    gen_server:cast(?SERVER, {register_usage, AgentPid, Model}).

update_model_performance(Model, ResponseMs, Success) ->
    gen_server:cast(?SERVER, {update_perf, Model, ResponseMs, Success}).

get_model_statistics() ->
    gen_server:call(?SERVER, get_statistics).

get_model_recommendations(UseCase) ->
    gen_server:call(?SERVER, {recommendations, UseCase}).

balance_model_load() ->
    gen_server:call(?SERVER, balance_load).

set_strategy(S) ->
    gen_server:call(?SERVER, {set_strategy, S}).

prefer_local(Bool) ->
    gen_server:call(?SERVER, {prefer_local, Bool}).

%%=============================================================================
%% gen_server
%%=============================================================================

init([]) ->
    Cloud = application:get_env(agents, default_model, <<"gpt-4.1-mini">>),
    {ok, #state{cloud_model = Cloud}}.

%%-----------------------------------------------------------------------------
handle_call({select, Opts}, _From, State) ->
    Result = do_select(Opts, State),
    {reply, Result, State};

handle_call(get_statistics, _From, State) ->
    Stats = maps:map(fun(_M, S) ->
        #{usage_count       => S#model_stats.usage_count,
          active_agents     => S#model_stats.active_agents,
          total_requests    => S#model_stats.total_requests,
          success_rate      => S#model_stats.success_rate,
          avg_response_ms   => S#model_stats.avg_response_ms,
          performance_score => S#model_stats.performance_score}
    end, State#state.model_stats),
    {reply, {ok, Stats}, State};

handle_call({recommendations, UseCase}, _From, State) ->
    HW       = safe_hw(),
    Vram     = vram(HW),
    Task     = use_case_to_task(UseCase),
    Cands    = local_model_registry:fitting_hardware_for_task(Vram, Task),
    Recs     = [M#model_def.id || M <- lists:sublist(
        lists:sort(fun(A, B) -> score_model(A, Task, Vram, false, State) >
                                score_model(B, Task, Vram, false, State) end,
                   Cands), 5)],
    {reply, {ok, Recs}, State};

handle_call(balance_load, _From, State) ->
    {reply, ok, State};   %% no-op: load info lives in runtime_manager

handle_call({set_strategy, S}, _From, State) ->
    {reply, ok, State#state{strategy = S}};

handle_call({prefer_local, B}, _From, State) ->
    {reply, ok, State#state{prefer_local = B}};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown}, State}.

%%-----------------------------------------------------------------------------
handle_cast({register_usage, AgentPid, Model}, State) ->
    Stats = bump_usage(maps:get(Model, State#state.model_stats, #model_stats{})),
    {noreply, State#state{
        model_stats  = maps:put(Model, Stats, State#state.model_stats),
        agent_models = maps:put(AgentPid, Model, State#state.agent_models)
    }};

handle_cast({update_perf, Model, Ms, Success}, State) ->
    Old   = maps:get(Model, State#state.model_stats, #model_stats{}),
    New   = update_perf(Old, Ms, Success),
    {noreply, State#state{model_stats = maps:put(Model, New, State#state.model_stats)}};

handle_cast(_Msg, State) -> {noreply, State}.

handle_info(_Msg, State) -> {noreply, State}.
terminate(_,_)            -> ok.
code_change(_,S,_)        -> {ok, S}.

%%=============================================================================
%% Core selection logic
%%=============================================================================

do_select(Opts, State) ->
    %% Local tier (the default, and the only one in local-only mode): use the
    %% endpoint and model llm_selector is configured with (VLLM_BASE_URL /
    %% LLM_MODEL, e.g. the FVLLMP proxy) rather than guessing from the
    %% hardware catalog, and never fall back to a cloud API.
    case catch llm_selector:get_config() of
        {ok, #{tier := <<"local">>} = Cfg} ->
            {Task, _} = classify_task(Opts),
            configured_result(Cfg, Task);
        _ ->
            catalog_select(Opts, State)
    end.

configured_result(#{model := Model, base_url := Url, api_key := Key}, Task) ->
    {ok, #{model        => Model,
           base_url     => Url,
           api_key      => Key,
           runtime      => local,
           task_type    => Task,
           source       => configured,
           context_k    => 32,
           tool_calling => true}}.

catalog_select(Opts, State) ->
    %% 1. Classify task
    {Task, _Conf} = classify_task(Opts),
    NeedTools     = maps:get(need_tools, Opts, false),
    Strategy      = maps:get(strategy,   Opts, State#state.strategy),

    %% 2. Check hardware
    HW   = safe_hw(),
    Vram = vram(HW),

    %% 3. Find fitting models
    Cands0 = local_model_registry:fitting_hardware_for_task(Vram, Task),
    Cands  = case NeedTools of
        true  -> [M || M <- Cands0, M#model_def.tool_calling];
        false -> Cands0
    end,

    %% 4. Check live runtimes (only if prefer_local is true)
    case State#state.prefer_local of
        false ->
            cloud_result(State#state.cloud_model, Task);
        true ->
            case local_runtime_manager:available_runtimes() of
                [] ->
                    %% No local runtime alive - fall back to cloud
                    ?LOG_WARNING("[MODEL_SEL] No local runtime alive, using cloud"),
                    cloud_result(State#state.cloud_model, Task);
                _Alive ->
                    case pick_best(Cands, Task, Vram, NeedTools, Strategy, State) of
                        {ok, Model} ->
                            endpoint_result(Model, Task);
                        {error, no_candidates} ->
                            ?LOG_WARNING("[MODEL_SEL] No local model fits HW+task "
                                         "(VRAM=~p, task=~p), using cloud", [Vram, Task]),
                            cloud_result(State#state.cloud_model, Task)
                    end
            end
    end.

%%-----------------------------------------------------------------------------
classify_task(Opts) ->
    case maps:get(task, Opts, undefined) of
        undefined -> {general, 0.5};    %% no task given
        TaskAtom ->
            {TaskAtom, 1.0}
    end.

%%-----------------------------------------------------------------------------
%% Pick best model from candidates using the requested strategy.
pick_best([], _Task, _Vram, _NT, _Strat, _State) ->
    {error, no_candidates};
pick_best(Cands, Task, Vram, _NeedTools, Strategy, State) ->
    Scored = [{score_model(M, Task, Vram, Strategy, State), M} || M <- Cands],
    Sorted = lists:sort(fun({Sa, _}, {Sb, _}) -> Sa > Sb end, Scored),
    [{_Score, Best} | _] = Sorted,
    {ok, Best}.

%%-----------------------------------------------------------------------------
%% Unified scorer.  Returns a float; higher = better.
score_model(M, Task, AvailVram, Strategy, State) ->
    Id = M#model_def.id,

    %% capability match - did the registry explicitly list this task?
    CapScore = case lists:member(Task, M#model_def.capabilities) of
        true  -> 1.0;
        false -> 0.4
    end,

    %% hardware headroom - prefer models that leave VRAM to spare
    VramMb    = M#model_def.vram_mb_q4,
    HWScore   = case AvailVram of
        unknown -> 0.5;   %% unknown  neutral score
        _       -> 1.0 - (VramMb / max(1, AvailVram)) * 0.5
    end,

    %% historical performance
    MS       = maps:get(Id, State#state.model_stats, #model_stats{}),
    PerfScore = MS#model_stats.performance_score,

    %% load penalty
    LoadPenalty = min(0.4, MS#model_stats.active_agents * 0.05),

    %% tier bonus (tier 1 is preferred for general use)
    TierBonus = case M#model_def.tier of 1 -> 0.1; _ -> 0.0 end,

    Base = CapScore * 0.35 + HWScore * 0.25 + PerfScore * 0.25
         + TierBonus * 0.10 - LoadPenalty * 0.05,

    case Strategy of
        performance  -> Base + PerfScore * 0.2;
        cost         -> Base - (M#model_def.params_b / 100.0) * 0.3;
        local_first  -> Base + 0.2;
        cloud_first  -> Base - 0.5;
        _            -> Base   %% balanced
    end.

%%-----------------------------------------------------------------------------
%% Build the result map for a local model.
endpoint_result(Model, Task) ->
    Id = Model#model_def.id,
    case local_runtime_manager:get_endpoint(Id) of
        {ok, #{base_url := Url, api_key := Key}} ->
            {ok, #{model      => Id,
                   base_url   => Url,
                   api_key    => Key,
                   runtime    => local,
                   task_type  => Task,
                   source     => local,
                   context_k  => Model#model_def.context_k,
                   tool_calling => Model#model_def.tool_calling}};
        {error, no_runtime} ->
            %% Runtime died between check and endpoint lookup - very rare
            {error, no_runtime}
    end.

%% Build the result map for the cloud fallback model.
cloud_result(CloudModel, Task) ->
    {ok, #{model       => CloudModel,
           base_url    => <<"https://api.openai.com/v1">>,
           api_key     => ensure_binary(os:getenv("OPENAI_API_KEY", "")),
           runtime     => cloud,
           task_type   => Task,
           source      => cloud,
           context_k   => 128,
           tool_calling => true}}.

%%=============================================================================
%% Stats helpers
%%=============================================================================

bump_usage(S) ->
    S#model_stats{usage_count   = S#model_stats.usage_count + 1,
                  active_agents = S#model_stats.active_agents + 1}.

update_perf(S, Ms, Success) ->
    Total  = S#model_stats.total_requests + 1,
    Failed = case Success of true -> S#model_stats.failed_requests;
                             false -> S#model_stats.failed_requests + 1 end,
    AvgMs  = (S#model_stats.avg_response_ms * S#model_stats.total_requests + Ms) / Total,
    SR     = (Total - Failed) / Total,
    Perf   = SR * 0.7 + max(0.0, min(1.0, (10000.0 - AvgMs) / 9000.0)) * 0.3,
    S#model_stats{total_requests    = Total,
                  failed_requests   = Failed,
                  avg_response_ms   = AvgMs,
                  success_rate      = SR,
                  performance_score = Perf}.

%%=============================================================================
%% Misc helpers
%%=============================================================================

safe_hw() ->
    try hardware_detector:get_profile()
    catch _:_ -> undefined
    end.

vram(undefined)  -> unknown;
vram(HW)         -> HW#hw.vram_mb.

use_case_to_task(<<"complex_reasoning">>) -> reasoning;
use_case_to_task(<<"fast_response">>)     -> fast;
use_case_to_task(<<"cost_effective">>)    -> fast;
use_case_to_task(<<"code">>)              -> code;
use_case_to_task(<<"math">>)              -> math;
use_case_to_task(<<"embeddings">>)        -> embeddings;
use_case_to_task(_)                       -> general.

ensure_binary(V) when is_binary(V) -> V;
ensure_binary(false)               -> <<>>;
ensure_binary(V) when is_list(V)   -> list_to_binary(V);
ensure_binary(V) when is_atom(V)   -> erlang:atom_to_binary(V, utf8);
ensure_binary(V)                   -> list_to_binary(io_lib:format("~p", [V])).
