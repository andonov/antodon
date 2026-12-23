%% learn_engine.erl — Core orchestrator gen_server
%%
%% Mirrors: agentlearn/engine.py  class Engine
%%
%% Architecture note: in-flight trace state lives in a private ETS table
%% so concurrent trace_call/4 invocations don't serialise through this
%% gen_server.  The engine is only called for:
%%   • get_knowledge/2   (synchronous — needs injector + store)
%%   • learn/2           (synchronous — runs the full learning cycle)
%%   • knowledge_*/eval_*/status/... management calls

-module(learn_engine).

-ifdef(TEST).
-export([instance_tags/2]).
-endif.
-behaviour(gen_server).

%% A validator that runs candidates itself (no agent runner needed)
-define(SELF_CONTAINED(M), (code:ensure_loaded(M) =:= {module, M} andalso erlang:function_exported(M, self_contained, 0))).

-include("learn.hrl").

%% API
-export([
    start_link/1,
    trace_call/4,
    get_knowledge/2,
    learn/2,
    knowledge_list/2,
    knowledge_show/2,
    knowledge_approve/2,
    knowledge_reject/2,
    knowledge_pin/2,
    knowledge_unpin/2,
    knowledge_audit/1,
    eval_add/3,
    eval_list/1,
    eval_import_csv/2,
    evaluate/3,
    compare_eval_runs/3,
    status/1,
    injection_lift/1,
    blame_analysis/2,
    set_agent_runner/2,
    annotate/3
]).
-export([learning_material/1]).   %% pure, for tests

%% gen_server callbacks
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

%% ---------------------------------------------------------------------------
%% Internal state
%% ---------------------------------------------------------------------------

-record(state, {
    config          :: #engine_config{},
    store_pid       :: pid(),
    traces_ets      :: ets:tid(),   %% in-flight trace state
    last_injection  :: #injection_result{},
    agent_runner    :: undefined | fun()
}).

%% ---------------------------------------------------------------------------
%% ETS key for an in-flight trace entry:
%% {TraceId, StartMs, TaskInput, Steps, InjectedIds, Metadata}
%% ---------------------------------------------------------------------------

-define(ETS_TRACE(Id,T0,Input,Steps,Injected,Meta),
        {Id, T0, Input, Steps, Injected, Meta}).

%% ---------------------------------------------------------------------------
%% API
%% ---------------------------------------------------------------------------

-spec start_link(#engine_config{}) -> {ok, pid()} | {error, term()}.
start_link(Config) ->
    Name = Config#engine_config.name,
    gen_server:start_link({local, Name}, ?MODULE, Config, []).

%% ---------------------------------------------------------------------------
%% trace_call/4 — the heart of the tracing machinery
%%
%% Runs Fun(Args) with full observe → eval → store lifecycle.
%% Called directly (not via gen_server cast) so multiple concurrent
%% traces can run without serialisation.
%%
%% Opts:
%%   auto_inject      => boolean()              (default: false)
%%   input_extractor  => fun([term()]) -> binary()
%%   output_extractor => fun(term()) -> binary()
%%   always_pass_knowledge => boolean()  with auto_inject, pass the knowledge
%%                                text as the last argument even when it is
%%                                empty (so Fun has one fixed arity)
%%   environment      => map()   kept on the trace for the signal, e.g.
%%                                #{device => <<"pump-x200">>} for
%%                                learn_metrics_signal
%%   trace_id         => binary() the trace's id (default: a new one), so
%%                                the caller can look its outcome up later
%%
%% Fun may throw {learn_skip, Reason} for runs that say nothing about
%% the agent (e.g. its model endpoint was unreachable): no trace is stored
%% and the throw is re-raised to the caller.
%% ---------------------------------------------------------------------------

-spec trace_call(pid(), fun(), list(), map()) -> term().
trace_call(Engine, Fun, Args, Opts) ->
    %% Fetch configuration we need from the gen_server state atomically
    {Config, StorePid, EtsTid} = internals(Engine),

    InExt  = maps:get(input_extractor,  Opts, fun default_input_extractor/1),
    OutExt = maps:get(output_extractor, Opts, fun default_output_extractor/1),
    AutoInject = maps:get(auto_inject, Opts, false),

    TaskInput = InExt(Args),
    %% A control run (only among runs that get knowledge) is asked without
    %% it; it records what it would have got, so injection_lift compares runs
    %% that had rules with runs that would have had the same kind.
    IsControl = AutoInject andalso is_control_run(Config#engine_config.control_percentage),

    %% Optionally pre-fetch knowledge and pass it as extra kwarg
    {KnowledgeText, InjectionResult, WouldInject} =
        case AutoInject andalso Config#engine_config.injection_enabled of
            true ->
                {Text, Inj} = fetch_injection(Config#engine_config.injector_mod, TaskInput, StorePid,
                                              maps:get(environment, Opts, #{})),
                case IsControl of
                    true  -> {<<>>, #injection_result{}, Inj#injection_result.items_injected};
                    false -> {Text, Inj, []}
                end;
            false -> {<<>>, #injection_result{}, []}
        end,

    %% Build actual argument list (inject knowledge if accepted by fun)
    AlwaysPass = maps:get(always_pass_knowledge, Opts, false),
    ActualArgs =
        case AutoInject andalso (KnowledgeText =/= <<>> orelse AlwaysPass) of
            true  -> Args ++ [KnowledgeText];   %% append; user fun must accept it
            false -> Args
        end,

    %% Start trace entry in ETS
    TraceId  = case maps:get(trace_id, Opts, undefined) of
        Given when is_binary(Given), Given =/= <<>> -> Given;
        _ -> learn_utils:new_id()
    end,
    NowMs    = erlang:system_time(millisecond),
    Meta0    = maps:get(environment, Opts, #{}),
    Meta     = case IsControl of true -> Meta0#{is_control => true, would_inject => WouldInject};
                                 false -> Meta0 end,
    ets:insert(EtsTid, {TraceId, NowMs, TaskInput, [], InjectionResult#injection_result.items_injected, Meta}),

    %% Run the actual agent function — pure observation, no modification
    TracerMod = Config#engine_config.tracer_mod,
    TracerMod:start_trace(TraceId, TaskInput, Meta),

    Result =
        try
            apply(Fun, ActualArgs)
        catch
            throw:{learn_skip, _} = Skip ->
                _ = TracerMod:end_trace(TraceId, #outcome{status = ?OUTCOME_PARTIAL}, <<>>),
                ets:delete(EtsTid, TraceId),
                throw(Skip);
            Class:Reason:Stack ->
                record_exception(EtsTid, TracerMod, StorePid,
                                 TraceId, TaskInput, Class, Reason, Stack,
                                 InjectionResult, IsControl,
                                 Config#engine_config.signal_mod),
                erlang:raise(Class, Reason, Stack)
        end,

    %% Evaluate outcome and persist
    FinalOutput = OutExt(Result),
    finalize_trace(EtsTid, TracerMod, StorePid,
                   TraceId, FinalOutput, InjectionResult, IsControl,
                   Config#engine_config.signal_mod),

    %% Report last injection to engine (best-effort cast)
    gen_server:cast(Engine, {last_injection, InjectionResult}),

    Result.

%% ---------------------------------------------------------------------------
%% get_knowledge/2
%% ---------------------------------------------------------------------------

-spec get_knowledge(pid(), binary()) -> binary().
get_knowledge(Engine, TaskInput) ->
    gen_server:call(Engine, {get_knowledge, TaskInput}, 30000).

%% ---------------------------------------------------------------------------
%% learn/2
%% ---------------------------------------------------------------------------

-spec learn(pid(), pos_integer()) -> #learning_report{}.
learn(Engine, MaxFixes) ->
    gen_server:call(Engine, {learn, MaxFixes}, 900000).   %% 15 min: candidates are validated on golden sets (model calls)

%% ---------------------------------------------------------------------------
%% Knowledge management
%% ---------------------------------------------------------------------------

knowledge_list(Engine, Status)  -> gen_server:call(Engine, {knowledge_list, Status}).
knowledge_show(Engine, Id)      -> gen_server:call(Engine, {knowledge_show, Id}).
knowledge_approve(Engine, Id)   -> gen_server:call(Engine, {knowledge_approve, Id}).
knowledge_reject(Engine, Id)    -> gen_server:call(Engine, {knowledge_reject, Id}).
knowledge_pin(Engine, Id)       -> gen_server:call(Engine, {knowledge_pin, Id}).
knowledge_unpin(Engine, Id)     -> gen_server:call(Engine, {knowledge_unpin, Id}).
knowledge_audit(Engine)         -> gen_server:call(Engine, knowledge_audit).

%% ---------------------------------------------------------------------------
%% Eval management
%% ---------------------------------------------------------------------------

eval_add(Engine, TaskInput, Opts) -> gen_server:call(Engine, {eval_add, TaskInput, Opts}).
eval_list(Engine)                 -> gen_server:call(Engine, eval_list).
eval_import_csv(Engine, Path)     -> gen_server:call(Engine, {eval_import_csv, Path}).

%% ---------------------------------------------------------------------------
%% Batch evaluation
%% ---------------------------------------------------------------------------

evaluate(Engine, AgentFun, Opts) ->
    gen_server:call(Engine, {evaluate, AgentFun, Opts}, 600000).

compare_eval_runs(Engine, BId, TId) ->
    gen_server:call(Engine, {compare_eval_runs, BId, TId}).

%% ---------------------------------------------------------------------------
%% Diagnostics
%% ---------------------------------------------------------------------------

status(Engine)               -> gen_server:call(Engine, status).
injection_lift(Engine)       -> gen_server:call(Engine, injection_lift).
blame_analysis(Engine, TId)  -> gen_server:call(Engine, {blame_analysis, TId}).
set_agent_runner(Engine, Fun)-> gen_server:cast(Engine, {set_agent_runner, Fun}).

%% Add to the environment of a run still in progress (inside its trace_call),
%% e.g. #{model_fallback => Model} once the smaller model answered.
-spec annotate(pid(), binary(), map()) -> ok.
annotate(Engine, TraceId, Extra) when is_map(Extra) ->
    {_, _, EtsTid} = internals(Engine),
    case ets:lookup(EtsTid, TraceId) of
        [Entry] when tuple_size(Entry) >= 6 ->
            true = ets:update_element(EtsTid, TraceId, {6, maps:merge(element(6, Entry), Extra)}),
            ok;
        _ -> ok
    end.

%% Is a scored trace something to learn rules from? Not a read-only replay
%% (an observation, scored neutral by design: it says nothing about the
%% answer), and not an answer of the smaller fallback model (its mistakes
%% are not the instance's to correct).
-spec learning_material(#trace{}) -> boolean().
learning_material(#trace{environment = Env, outcome = O}) ->
    Observation = maps:get(observe_only, Env, false) =:= true orelse
        (is_record(O, outcome) andalso is_binary(O#outcome.signal_source) andalso
         binary:match(O#outcome.signal_source, <<":observation">>) =/= nomatch),
    not Observation andalso not maps:is_key(model_fallback, Env).

%% ===========================================================================
%% gen_server callbacks
%% ===========================================================================

init(Config) ->
    %% Push vLLM endpoint into persistent_term so all LLM calls use it
    learn_llm_cfg:set(#{
        chat_url => Config#engine_config.vllm_base_url,
        api_key  => Config#engine_config.vllm_api_key,
        model    => Config#engine_config.model
    }),

    %% Locate the store (started by learn_sup)
    StorePid = whereis(learn_store),
    true     = is_pid(StorePid),

    EtsTid = ets:new(learn_traces_inflight,
                     [set, public, {keypos, 1}, {write_concurrency, true}]),

    State = #state{
        config         = Config,
        store_pid      = StorePid,
        traces_ets     = EtsTid,
        last_injection = #injection_result{},
        agent_runner   = Config#engine_config.agent_runner
    },
    %% What trace_call/4 needs, readable without asking this process: a learn
    %% cycle runs here and takes as long as its model calls, and runs must not
    %% wait for it. Set once; it never changes while the engine lives.
    persistent_term:put({?MODULE, self()}, {Config, StorePid, EtsTid}),
    logger:info("[learn] engine started  model=~s  vllm=~s",
                [Config#engine_config.model, Config#engine_config.vllm_base_url]),
    {ok, State}.

%% ---------------------------------------------------------------------------
handle_call(get_internals, _From, State) ->
    Reply = {State#state.config, State#state.store_pid, State#state.traces_ets},
    {reply, Reply, State};

handle_call(get_last_injection, _From, State) ->
    {reply, State#state.last_injection, State};

handle_call({get_knowledge, TaskInput}, _From, State) ->
    case State#state.config#engine_config.injection_enabled of
        false ->
            {reply, {<<>>, #injection_result{}}, State};
        true ->
            InjMod = State#state.config#engine_config.injector_mod,
            Result = try
                InjMod:inject(TaskInput, State#state.store_pid)
            catch E:R ->
                logger:warning("[engine] injection failed: ~p:~p", [E, R]),
                #injection_result{}
            end,
            %% Return {Text, InjectionResult} tuple — caller gets both
            %% in one round-trip, eliminating the get_last_injection race
            {reply, {Result#injection_result.system_prompt_additions, Result},
             State#state{last_injection = Result}}
    end;

handle_call({learn, MaxFixes}, _From, State) ->
    Report = run_learn_cycle(State, MaxFixes),
    {reply, Report, State};

%% --- Knowledge management ---
handle_call({knowledge_list, Status}, _From, #state{store_pid = S} = State) ->
    Items = learn_store:list_all(S, Status),
    {reply, Items, State};

handle_call({knowledge_show, Id}, _From, #state{store_pid = S} = State) ->
    {reply, learn_store:get_item(S, Id), State};

handle_call({knowledge_approve, Id}, _From, #state{store_pid = S} = State) ->
    Reply = case learn_store:get_item(S, Id) of
        undefined -> undefined;
        Item when Item#knowledge_item.status =:= ?KS_CANDIDATE;
                   Item#knowledge_item.status =:= ?KS_VALIDATED ->
            Updated = Item#knowledge_item{status = ?KS_ACTIVE},
            learn_store:update_item(S, Updated),
            Updated;
        Item ->
            logger:warning("Cannot approve item ~s with status ~p",
                          [Id, Item#knowledge_item.status]),
            undefined
    end,
    {reply, Reply, State};

handle_call({knowledge_reject, Id}, _From, #state{store_pid = S} = State) ->
    Reply = case learn_store:get_item(S, Id) of
        undefined -> undefined;
        Item ->
            Updated = Item#knowledge_item{status = ?KS_ARCHIVED},
            learn_store:update_item(S, Updated),
            Updated
    end,
    {reply, Reply, State};

handle_call({knowledge_pin, Id}, _From, #state{store_pid = S} = State) ->
    Reply = case learn_store:get_item(S, Id) of
        undefined -> undefined;
        Item ->
            Updated = Item#knowledge_item{priority = pinned},
            learn_store:update_item(S, Updated),
            Updated
    end,
    {reply, Reply, State};

handle_call({knowledge_unpin, Id}, _From, #state{store_pid = S} = State) ->
    Reply = case learn_store:get_item(S, Id) of
        undefined -> undefined;
        Item ->
            Updated = Item#knowledge_item{priority = normal},
            learn_store:update_item(S, Updated),
            Updated
    end,
    {reply, Reply, State};

handle_call(knowledge_audit, _From, #state{store_pid = S} = State) ->
    {reply, compute_audit(S), State};

%% --- Eval ---
handle_call({eval_add, TaskInput, Opts}, _From, #state{store_pid = S} = State) ->
    Case = #eval_case{
        eval_id         = learn_utils:new_id(),
        task_input      = TaskInput,
        expected_output = maps:get(expected_output, Opts, undefined),
        judge_prompt    = maps:get(judge_prompt, Opts, undefined),
        tags            = maps:get(tags, Opts, []),
        source          = <<"manual">>,
        created_at      = erlang:system_time(millisecond)
    },
    learn_store:store_eval_case(S, Case),
    {reply, Case, State};

handle_call(eval_list, _From, #state{store_pid = S} = State) ->
    {reply, learn_store:list_eval_cases(S, []), State};

handle_call({eval_import_csv, Path}, _From, #state{store_pid = S} = State) ->
    Cases = learn_evaluator:import_csv(Path),
    lists:foreach(fun(C) -> learn_store:store_eval_case(S, C) end, Cases),
    {reply, length(Cases), State};

handle_call({evaluate, AgentFun, Opts}, _From, #state{store_pid = S, config = Cfg} = State) ->
    SignalMod = Cfg#engine_config.signal_mod,
    Cases     = learn_store:list_eval_cases(S, []),
    Report    = learn_evaluator:run(AgentFun, Cases, SignalMod, Opts),
    learn_store:store_eval_run(S, Report),
    {reply, Report, State};

handle_call({compare_eval_runs, BId, TId}, _From, #state{store_pid = S} = State) ->
    Baseline  = learn_store:get_eval_run(S, BId),
    Treatment = learn_store:get_eval_run(S, TId),
    Reply = case {Baseline, Treatment} of
        {undefined, _} -> {error, {not_found, BId}};
        {_, undefined} -> {error, {not_found, TId}};
        {B, T}         -> {ok, learn_evaluator:compare(B, T)}
    end,
    {reply, Reply, State};

handle_call(status, _From, #state{store_pid = S} = State) ->
    {reply, compute_status(S), State};

handle_call(injection_lift, _From, #state{store_pid = S} = State) ->
    {reply, compute_lift(S), State};

handle_call({blame_analysis, TraceId}, _From, #state{store_pid = S} = State) ->
    {reply, compute_blame(S, TraceId), State};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

%% ---------------------------------------------------------------------------
handle_cast({last_injection, Injection}, State) ->
    {noreply, State#state{last_injection = Injection}};

handle_cast({set_agent_runner, Fun}, State) ->
    {noreply, State#state{agent_runner = Fun}};

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) -> {noreply, State}.

terminate(_Reason, _State) ->
    _ = persistent_term:erase({?MODULE, self()}),
    ok.

%% The engine's fixed setup, without a call (see init/1); a call only for an
%% engine started before that existed.
internals(Engine) ->
    Pid = case Engine of
        P when is_pid(P) -> P;
        Name -> whereis(Name)
    end,
    try persistent_term:get({?MODULE, Pid})
    catch error:badarg -> gen_server:call(Engine, get_internals)
    end.

code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% ===========================================================================
%% Internal helpers
%% ===========================================================================

default_input_extractor([H | _]) when is_binary(H) -> H;
default_input_extractor([H | _]) -> iolist_to_binary(io_lib:format("~p", [H]));
default_input_extractor([])      -> <<>>.

default_output_extractor(R) when is_binary(R) -> R;
default_output_extractor(R) -> iolist_to_binary(io_lib:format("~p", [R])).

is_control_run(+0.0) -> false;
is_control_run(Pct) -> rand:uniform() < Pct.

%% ---------------------------------------------------------------------------
%% fetch_injection — calls injector module and returns {text, result}
%% ---------------------------------------------------------------------------
%% An injector exporting inject/3 also gets the run's environment (e.g. the
%% instance, so it offers only that instance's knowledge).
fetch_injection(InjMod, TaskInput, StorePid, Env) ->
    try
        _ = code:ensure_loaded(InjMod),   %% function_exported/3 needs it loaded
        R = case erlang:function_exported(InjMod, inject, 3) of
            true  -> InjMod:inject(TaskInput, StorePid, Env);
            false -> InjMod:inject(TaskInput, StorePid)
        end,
        {R#injection_result.system_prompt_additions, R}
    catch E:Reason ->
        logger:warning("Injection failed: ~p:~p", [E, Reason]),
        {<<>>, #injection_result{}}
    end.

%% ---------------------------------------------------------------------------
%% record_exception — store a failed trace when the agent fun crashes
%% ---------------------------------------------------------------------------
record_exception(EtsTid, TracerMod, StorePid, TraceId, TaskInput,
                 Class, Reason, _Stack, InjResult, IsControl, _SignalMod) ->
    ErrorStep = #step{
        step_id       = learn_utils:new_id(),
        step_type     = ?STEP_ERROR,
        input_context = TaskInput,
        decision      = <<"run agent fun">>,
        result        = iolist_to_binary(io_lib:format("~p:~p", [Class, Reason])),
        timestamp     = erlang:system_time(millisecond)
    },
    TracerMod:record_step(TraceId, ErrorStep),
    Outcome = #outcome{
        status        = ?OUTCOME_FAILURE,
        score         = 0.0,
        reasoning     = iolist_to_binary(io_lib:format("Agent raised ~p:~p", [Class, Reason]))
    },
    TraceObj = TracerMod:end_trace(TraceId, Outcome, <<>>),
    TraceWithEnv = case IsControl of
        true  -> TraceObj#trace{environment = #{is_control => true},
                                injected_knowledge = InjResult#injection_result.items_injected};
        false -> TraceObj#trace{injected_knowledge = InjResult#injection_result.items_injected}
    end,
    learn_store:store_trace(StorePid, TraceWithEnv),
    ets:delete(EtsTid, TraceId).

%% ---------------------------------------------------------------------------
%% finalize_trace — evaluate outcome, persist, update effectiveness
%% ---------------------------------------------------------------------------
finalize_trace(EtsTid, TracerMod, StorePid,
               TraceId, FinalOutput, InjResult, IsControl, SignalMod) ->
    TempOutcome = #outcome{status = ?OUTCOME_PARTIAL, score = 0.5},
    %% The run's environment (trace_call's `environment` option + is_control)
    %% from the ETS entry, so the signal sees it whatever the tracer keeps.
    Env = case ets:lookup(EtsTid, TraceId) of
        [{_, _, _, _, _, M}] -> M;
        _                    -> #{}
    end,
    TraceObj0a  = TracerMod:end_trace(TraceId, TempOutcome, FinalOutput),
    TraceObj0   = TraceObj0a#trace{environment = maps:merge(TraceObj0a#trace.environment, Env)},

    Outcome = try
        SignalMod:evaluate(TraceObj0#trace{final_output = FinalOutput})
    catch E:R ->
        logger:warning("Signal evaluation failed: ~p:~p", [E, R]),
        #outcome{status = ?OUTCOME_PARTIAL, score = 0.5,
                 reasoning = iolist_to_binary(io_lib:format("Eval error: ~p:~p", [E, R]))}
    end,

    TraceObj = TraceObj0#trace{
        outcome            = Outcome,
        final_output       = FinalOutput,
        injected_knowledge = InjResult#injection_result.items_injected,
        environment        = case IsControl of
            true  -> (TraceObj0#trace.environment)#{is_control => true};
            false -> TraceObj0#trace.environment
        end
    },
    learn_store:store_trace(StorePid, TraceObj),
    ets:delete(EtsTid, TraceId),

    %% A pending outcome is not a verdict yet: learn_deferred updates
    %% effectiveness once the real outcome is known.
    case learn_signal:is_pending(Outcome) of
        true  -> ok;
        false -> update_effectiveness(StorePid, InjResult#injection_result.items_injected, Outcome)
    end.

-spec update_effectiveness(pid(), [binary()], #outcome{}) -> ok.
update_effectiveness(StorePid, ItemIds, #outcome{status = Status}) ->
    Helped = Status =:= ?OUTCOME_SUCCESS,
    lists:foreach(fun(ItemId) ->
        catch learn_store:update_effectiveness(StorePid, ItemId, Helped)
    end, ItemIds).

%% ---------------------------------------------------------------------------
%% run_learn_cycle — mirrors engine.py learn()
%% ---------------------------------------------------------------------------
run_learn_cycle(#state{store_pid = S, config = Cfg,
                       agent_runner = AgentRunner} = _State, MaxFixes) ->
    T0 = erlang:system_time(millisecond),
    Report0 = #learning_report{},

    %% Pending traces (deferred signal still waiting) are not ready to learn from
    Traces = [T || T <- learn_store:get_unanalyzed_traces(S, 50, true),
                   not learn_signal:is_pending(T)],
    case Traces of
        [] ->
            logger:info("No unanalyzed traces."),
            Report0#learning_report{duration_ms = elapsed(T0)};
        _ ->
            ActiveCount = length(learn_store:list_all(S, <<"active">>)),
            EvalCount   = learn_store:count_eval_cases(S),
            QuickWin    = ActiveCount =:= 0 andalso EvalCount < ?QUICK_WIN_EVAL_THRESHOLD,

            %% Step 1: Analyze
            AnalyzerMod = Cfg#engine_config.analyzer_mod,
            {Candidates, Analyzed} = lists:foldl(
                fun(Trace, {CandAcc, AnalAcc}) ->
                    case {Trace#trace.outcome, learning_material(Trace)} of
                        {#outcome{status = ?OUTCOME_SUCCESS}, _} ->
                            learn_store:mark_trace_analyzed(S, Trace#trace.trace_id, Trace#trace.outcome),
                            {CandAcc, AnalAcc + 1};
                        {#outcome{status = ?OUTCOME_FAILURE}, false} ->
                            %% a failure, but an observation or a fallback answer: nothing to learn
                            logger:notice("[learn] failed trace ~s not analysed: an observation or a fallback answer",
                                          [Trace#trace.trace_id]),
                            learn_store:mark_trace_analyzed(S, Trace#trace.trace_id, Trace#trace.outcome),
                            {CandAcc, AnalAcc + 1};
                        {_, false} ->
                            %% an observation or a fallback answer: nothing to learn
                            learn_store:mark_trace_analyzed(S, Trace#trace.trace_id, Trace#trace.outcome),
                            {CandAcc, AnalAcc + 1};
                        _ ->
                            NewCands = try AnalyzerMod:analyze_single(Trace)
                                       catch _:_ -> [] end,
                            learn_store:mark_trace_analyzed(S, Trace#trace.trace_id, Trace#trace.outcome),
                            {CandAcc ++ NewCands, AnalAcc + 1}
                    end
                end,
                {[], 0},
                Traces
            ),

            Report1 = Report0#learning_report{
                traces_analyzed     = Analyzed,
                candidates_generated= length(Candidates)
            },

            %% Step 2: Validate + promote
            EvalSet = learn_store:list_eval_cases(S, []),
            Report2 = lists:foldl(
                fun(Candidate, Rpt) ->
                    validate_and_promote(Candidate, EvalSet, S, Cfg,
                                         AgentRunner, QuickWin, Rpt)
                end,
                Report1,
                lists:sublist(Candidates, MaxFixes)
            ),

            %% Step 3: Auto-deprecate underperforming items
            Active  = learn_store:list_all(S, <<"active">>),
            Deprecated = lists:foldl(
                fun(Item, N) ->
                    case Item#knowledge_item.times_injected >= ?MIN_INJECTIONS_FOR_JUDGMENT
                         andalso Item#knowledge_item.effectiveness_rate < ?DEPRECATION_THRESHOLD of
                        true ->
                            Id = Item#knowledge_item.item_id,
                            learn_store:deprecate(S, Id, <<"effectiveness_decay">>),
                            N + 1;
                        false -> N
                    end
                end,
                0, Active
            ),

            Report2#learning_report{
                knowledge_deprecated = Deprecated,
                duration_ms          = elapsed(T0)
            }
    end.

%% ---------------------------------------------------------------------------
%% validate_and_promote — mirrors engine.py _validate_and_promote / _quick_win
%% ---------------------------------------------------------------------------
validate_and_promote(Candidate, EvalSet, StorePid, Cfg, AgentRunner, QuickWin, Rpt) ->
    VldMod  = Cfg#engine_config.validator_mod,
    ApproveCb = Cfg#engine_config.approval_callback,
    SelfContained = ?SELF_CONTAINED(VldMod),

    if QuickWin ->
        %% Quick-win: prompt via approval callback or just promote
        Approved = case ApproveCb of
            undefined -> true;   %% headless: auto-promote in quick-win
            Fn        -> Fn(Candidate)
        end,
        promote_or_reject(Approved, Candidate, 0.0, 0, StorePid, Rpt);

    AgentRunner =:= undefined andalso not SelfContained ->
        %% No runner registered — fall through to approval callback
        Approved = case ApproveCb of
            undefined -> false;
            Fn        -> Fn(Candidate)
        end,
        promote_or_reject(Approved, Candidate, 0.0, 0, StorePid, Rpt);

    true ->
        try
            VldResult = VldMod:validate(Candidate, EvalSet, AgentRunner, ApproveCb),
            case VldResult#validation_result.passed of
                true ->
                    Rpt1 = promote_or_reject(true, Candidate,
                                             VldResult#validation_result.improvement,
                                             VldResult#validation_result.regression_count, StorePid, Rpt),
                    Action = case Rpt1#learning_report.candidates_promoted > Rpt#learning_report.candidates_promoted of
                                 true -> promoted;
                                 false -> unsaved
                             end,
                    Detail = #{fix_id     => Candidate#candidate_fix.fix_id,
                               action     => Action,
                               improvement=> VldResult#validation_result.improvement},
                    Rpt1#learning_report{details = Rpt1#learning_report.details ++ [Detail]};
                false ->
                    %% why a correction did not become a rule, for whoever looks
                    logger:notice("[learn] candidate ~s rejected by validation (improvement ~p, ~p regressions): ~ts",
                                  [Candidate#candidate_fix.fix_id, VldResult#validation_result.improvement,
                                   VldResult#validation_result.regression_count,
                                   string:slice(Candidate#candidate_fix.content, 0, 160)]),
                    Rpt#learning_report{
                        candidates_validated = Rpt#learning_report.candidates_validated + 1,
                        candidates_rejected  = Rpt#learning_report.candidates_rejected  + 1}
            end
        catch E:R ->
            logger:error("Validation failed for ~s: ~p:~p",
                        [Candidate#candidate_fix.fix_id, E, R]),
            Rpt#learning_report{
                candidates_validated = Rpt#learning_report.candidates_validated + 1,
                candidates_rejected  = Rpt#learning_report.candidates_rejected  + 1}
        end
    end.

promote_or_reject(true, Candidate, Improvement, Regressions, StorePid, Rpt) ->
    Item0 = candidate_to_item(Candidate, Improvement, Regressions),
    Item = Item0#knowledge_item{tags = lists:usort(Item0#knowledge_item.tags ++
                                       instance_tags(StorePid, Candidate#candidate_fix.source_trace_ids))},
    %% promoted only once the store has kept it (the review of 20 December 2026: a write that
    %% failed was counted as promoted)
    Rpt1 = Rpt#learning_report{candidates_validated = Rpt#learning_report.candidates_validated + 1},
    case learn_store:store_knowledge(StorePid, Item) of
        ok ->
            Rpt1#learning_report{candidates_promoted = Rpt#learning_report.candidates_promoted + 1};
        Other ->
            logger:warning("[learn] candidate ~s validated but not kept yet: ~p (in memory; the store tries again)",
                           [Candidate#candidate_fix.fix_id, Other]),
            Rpt1#learning_report{candidates_unsaved = Rpt#learning_report.candidates_unsaved + 1}
    end;
promote_or_reject(false, _Candidate, _Imp, _Reg, _StorePid, Rpt) ->
    Rpt#learning_report{
        candidates_validated = Rpt#learning_report.candidates_validated + 1,
        candidates_rejected  = Rpt#learning_report.candidates_rejected  + 1}.

%% "instance:<id>" for each instance (`profile` in a run's environment) the
%% knowledge was learned from: the injector offers it only to those. Runs of
%% no instance add nothing, so knowledge learned only from them is general.
instance_tags(StorePid, TraceIds) ->
    lists:usort([<<"instance:", P/binary>>
                 || Id <- TraceIds,
                    #trace{environment = #{profile := P}} <- [catch learn_store:get_trace(StorePid, Id)],
                    is_binary(P)]).

candidate_to_item(C, Improvement, Regressions) ->
    #knowledge_item{
        item_id                 = learn_utils:new_id(),
        fix_type                = C#candidate_fix.fix_type,
        content                 = C#candidate_fix.content,
        applies_when            = C#candidate_fix.applies_when,
        source_trace_ids        = C#candidate_fix.source_trace_ids,
        status                  = ?KS_ACTIVE,
        validation_improvement  = Improvement,
        validation_regressions  = Regressions,
        created_at              = erlang:system_time(millisecond)
    }.

%% ---------------------------------------------------------------------------
%% compute_audit
%% ---------------------------------------------------------------------------
compute_audit(StorePid) ->
    Active = learn_store:list_all(StorePid, <<"active">>),
    {Declining, NeverInjected, Insufficient} = lists:foldl(
        fun(Item, {D, N, I}) ->
            TI = Item#knowledge_item.times_injected,
            ER = Item#knowledge_item.effectiveness_rate,
            Id = Item#knowledge_item.item_id,
            if TI =:= 0 ->
                {D, [Id | N], I};
               TI < ?MIN_INJECTIONS_FOR_JUDGMENT ->
                {D, N, [Id | I]};
               ER < ?DEPRECATION_THRESHOLD ->
                {[#{item_id => Id, effectiveness_rate => ER, times_injected => TI} | D], N, I};
               true ->
                {D, N, I}
            end
        end,
        {[], [], []},
        Active
    ),
    Rated = [I || I <- Active, I#knowledge_item.times_injected >= ?MIN_INJECTIONS_FOR_JUDGMENT],
    AvgEff = case Rated of
        [] -> 0.0;
        _  -> lists:sum([I#knowledge_item.effectiveness_rate || I <- Rated]) / length(Rated)
    end,
    #audit_report{
        declining_effectiveness = Declining,
        never_injected          = NeverInjected,
        insufficient_data       = Insufficient,
        total_active            = length(Active),
        avg_effectiveness       = AvgEff
    }.

%% ---------------------------------------------------------------------------
%% compute_status
%% ---------------------------------------------------------------------------
compute_status(StorePid) ->
    KCounts = learn_store:count_by_status(StorePid),
    TCounts = learn_store:count_traces(StorePid),

    AllTraces   = learn_store:get_traces(StorePid, 200),
    {BaseAcc, CurAcc, Improvement} = accuracy_trend(AllTraces),

    EvalCount   = learn_store:count_eval_cases(StorePid),
    ActiveKnow  = maps:get(active, KCounts, 0),
    TotalTraces = maps:get(total, TCounts, 0),
    Milestones  = compute_milestones(TotalTraces, EvalCount, ActiveKnow),

    #engine_status{
        knowledge_active    = ActiveKnow,
        knowledge_candidate = maps:get(candidate, KCounts, 0),
        knowledge_deprecated= maps:get(deprecated, KCounts, 0),
        knowledge_total     = maps:fold(fun(_, V, A) -> A + V end, 0, KCounts),
        traces_total        = TotalTraces,
        traces_success      = maps:get(success, TCounts, 0),
        traces_failure      = maps:get(failure, TCounts, 0),
        traces_partial      = maps:get(partial, TCounts, 0),
        traces_unanalyzed   = maps:get(unanalyzed, TCounts, 0),
        eval_cases          = EvalCount,
        baseline_accuracy   = BaseAcc,
        current_accuracy    = CurAcc,
        improvement         = Improvement,
        next_milestones     = Milestones
    }.

accuracy_trend(Traces) when length(Traces) < 10 -> {undefined, undefined, undefined};
accuracy_trend(Traces) ->
    %% Traces are ordered DESC (newest first)
    First10 = lists:nthtail(max(0, length(Traces) - 10), Traces),
    Last10  = lists:sublist(Traces, 10),
    BaseAcc = success_rate(First10),
    CurAcc  = success_rate(Last10),
    {BaseAcc, CurAcc, CurAcc - BaseAcc}.

success_rate(Traces) ->
    Successes = length([T || T <- Traces,
                             T#trace.outcome =/= undefined,
                             T#trace.outcome#outcome.status =:= ?OUTCOME_SUCCESS]),
    Successes / max(length(Traces), 1).

compute_milestones(TotalTraces, EvalCount, ActiveKnow) ->
    M1 = case TotalTraces < 20 of
        true  -> [iolist_to_binary(io_lib:format("Collect ~w more traces to start learning",
                                                  [20 - TotalTraces]))];
        false -> []
    end,
    M2 = case EvalCount < 5 of
        true  -> [iolist_to_binary(io_lib:format("Add ~w more eval cases to enable validation",
                                                  [5 - EvalCount]))];
        false -> []
    end,
    M3 = case ActiveKnow =:= 0 of
        true  -> [<<"Run learn/1 to extract your first knowledge">>];
        false -> []
    end,
    M1 ++ M2 ++ M3.

%% ---------------------------------------------------------------------------
%% compute_lift — mirrors engine.py injection_lift()
%% ---------------------------------------------------------------------------
%% Runs that got knowledge (treatment) against control runs that would have
%% got some (would_inject), both scored and not mere observations; runs
%% with nothing to inject say nothing about the knowledge.
compute_lift(StorePid) ->
    AllTraces = learn_store:get_traces(StorePid, 500),
    Scored = [T || T <- AllTraces, T#trace.outcome =/= undefined,
                   T#trace.outcome#outcome.score =/= undefined,
                   not learn_signal:is_pending(T#trace.outcome),
                   maps:get(observe_only, T#trace.environment, false) =/= true],
    {Control, Rest} = lists:partition(
        fun(T) -> maps:get(is_control, T#trace.environment, false) end, Scored),
    Treatment = [T || T <- Rest, T#trace.injected_knowledge =/= []],
    lift_report(Treatment, [T || T <- Control, maps:get(would_inject, T#trace.environment, []) =/= []]).

lift_report(Treatment, Control) ->
    TScores = [T#trace.outcome#outcome.score || T <- Treatment],
    CScores = [T#trace.outcome#outcome.score || T <- Control],
    case {TScores, CScores} of
        {[], _} -> #lift_report{recommendation = <<"Not enough data.">>};
        {_, []} -> #lift_report{recommendation = <<"Not enough data.">>};
        _ ->
            TAvg = avg(TScores),
            CAvg = avg(CScores),
            Lift = TAvg - CAvg,
            Conf = learn_statistical_validator:welchs_t_test(CScores, TScores),
            Sig  = Conf >= 0.8,
            #lift_report{
                treatment_avg   = TAvg,
                control_avg     = CAvg,
                lift            = Lift,
                significant     = Sig,
                treatment_count = length(TScores),
                control_count   = length(CScores),
                recommendation  = case Lift > 0 andalso Sig of
                    true  -> <<"Knowledge injection is helping">>;
                    false -> <<"Knowledge injection may not be providing value">>
                end
            }
    end.

%% ---------------------------------------------------------------------------
%% compute_blame
%% ---------------------------------------------------------------------------
compute_blame(StorePid, TraceId) ->
    case learn_store:get_trace(StorePid, TraceId) of
        undefined ->
            #blame_report{trace_id = TraceId, recommendation = <<"Trace not found">>};
        #trace{injected_knowledge = []} ->
            #blame_report{trace_id = TraceId,
                          recommendation = <<"No knowledge was injected in this trace">>};
        Trace ->
            RecentTraces = learn_store:get_traces(StorePid, 20),
            Candidates = lists:filtermap(
                fun(ItemId) ->
                    case learn_store:get_item(StorePid, ItemId) of
                        undefined -> false;
                        Item ->
                            IsNew = Item#knowledge_item.times_injected < 10,
                            RecentFailures = length([
                                T || T <- RecentTraces,
                                     T#trace.outcome =/= undefined,
                                     T#trace.outcome#outcome.status =:= ?OUTCOME_FAILURE,
                                     lists:member(ItemId, T#trace.injected_knowledge)
                            ]),
                            case IsNew orelse RecentFailures > 5 of
                                true ->
                                    {true, #{
                                        item_id            => ItemId,
                                        is_new             => IsNew,
                                        recent_failure_rate=> RecentFailures / max(length(RecentTraces), 1),
                                        content_preview    => binary:part(Item#knowledge_item.content,
                                                                          0, min(100, byte_size(Item#knowledge_item.content))),
                                        effectiveness_rate => Item#knowledge_item.effectiveness_rate
                                    }};
                                false -> false
                            end
                    end
                end,
                Trace#trace.injected_knowledge
            ),
            HasNew = lists:any(fun(C) -> maps:get(is_new, C, false) end, Candidates),
            Rec = if
                HasNew -> <<"Review new items — recently promoted knowledge may be causing issues"/utf8>>;
                Candidates =:= [] -> <<"Likely unrelated to knowledge">>;
                true -> <<"Some items show high failure correlation">>
            end,
            #blame_report{trace_id = TraceId, candidates = Candidates, recommendation = Rec}
    end.

%% ---------------------------------------------------------------------------
%% Utility
%% ---------------------------------------------------------------------------
elapsed(T0) -> erlang:system_time(millisecond) - T0.

avg([]) -> 0.0;
avg(Xs) -> lists:sum(Xs) / length(Xs).
