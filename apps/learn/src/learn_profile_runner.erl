%% learn_profile_runner.erl
%% Chats with an eagent instance (a device profile) through its 8-phase
%% pipeline (eagent_pipeline), as agentlearn runs:
%%   - a routine request is answered by a learned procedure without the
%%     model; that fast run is traced too, so its outcome counts towards the
%%     procedure's maturity (fast_path);
%%   - anything else goes to the agent: learned rules are added to the
%%     message, the run is traced with the device id and may become a
%%     procedure, which matures once this trace scores success.
%% learn_metrics_signal scores runs from the device's metrics, and a
%% learn cycle starts once enough runs have piled up.
%%
%%   {ok, #{reply := Text, path := fast | deep}} =
%%       learn_profile_runner:chat(<<"pump-x200">>, <<"Pressure is high, why?">>)
%%
%% Needs the agents app in the node (run.sh) with the agentlearn
%% application running. The engine is started on first use under
%% learn_sup, registered as learn_profile_engine, with:
%%   signal    learn_metrics_signal
%%   validator learn_golden_validator (a candidate rule is tried on its
%%             instance's golden set with and without it)
%%   model     learn_llm_cfg (AGENTLEARN_LLM_* / VLLM_*, LLM_MODEL)
%%
%% Control runs: a share of the model runs that would get learned rules is
%% asked without them (EAGENT_LEARN_CONTROL_PCT, default 0.1), so their
%% effect is measured (learn_engine:injection_lift/1, /api/v1/learning/report).
%%
%% agentlearn app env:
%%   profile_learn_threshold  unanalyzed traces that trigger a learn cycle (10)
%%   profile_validator        validator module (learn_golden_validator)
-module(learn_profile_runner).

-include("learn.hrl").

-export([chat/2, chat/3, engine/0, learn/0, status/0, with_knowledge/2]).
-export([status_map/0, learn_map/0, lift_map/0]).   %% plain maps for /api/learning
-export([maybe_learn/0, settled/1]).     %% also called when a pending run settles
-export([answer_outcome/3]).              %% for tests
-export([trace_outcome/1]).              %% fast_path: has a run scored yet?
-export([feedback/3, feedback/4]).       %% a person's verdict on a run
-export([knowledge_for/2]).              %% the rules a request of an instance gets
-export([forget_instance/1, retire_orphan_rules/0]).   %% rules of instances that are gone
-export([rules_of/1, set_rule_status/3]).                %% an owner's view of its instance's rules

-define(ENGINE, learn_profile_engine).
-define(LEARNER, learn_profile_learner).

%% Opts: environment => map() merged into the run's environment (e.g.
%% settle_ms, metric_goals for learn_metrics_signal); mode, requester
%% and notify as eagent_pipeline takes them.
-spec chat(binary(), binary()) -> {ok, map()} | {error, term()}.
chat(ProfileId, Message) ->
    chat(ProfileId, Message, #{}).

-spec chat(binary(), binary(), map()) -> {ok, map()} | {error, term()}.
chat(ProfileId, Message, Opts) ->
    AgentId = <<"profile-", ProfileId/binary>>,
    Env = maps:merge(maps:get(environment, Opts, #{}),
                     #{device => ProfileId, profile => ProfileId, agent_id => AgentId,
                       on_settled => {?MODULE, settled, [ProfileId]}}),
    Thread = eagent_chat:thread(Opts),
    PipelineOpts = (maps:with([mode, requester, notify], Opts))#{
        agent_id => AgentId,
        deep => fun(Msg) -> deep_run(ProfileId, Msg, Env, Thread) end,
        on_fast => fun(ProcId, Msg, Reply) -> trace_fast_run(ProcId, Msg, Reply, Env) end},
    Result = eagent_pipeline:run(ProfileId, Message, PipelineOpts),
    maybe_learn(),
    case Result of
        {ok, R} -> {ok, R#{learning => true}};
        Err     -> Err
    end.

%% The deep path: the agent (the model), with learned rules, as a traced run.
%% The product's policy may say there is no model (models:endpoint/2): then
%% nothing is started or traced, and the pipeline answers on its template path.
deep_run(ProfileId, Message, Env, Thread) ->
    case models:endpoint(learn, #{instance => ProfileId}) of
        {none, Why} -> {error, {no_model, Why}};
        _ -> deep_run1(ProfileId, Message, Env, Thread)
    end.

deep_run1(ProfileId, Message, Env, Thread) ->
    case device_profiles:start_agent(ProfileId) of
        {ok, #{pid := Agent}} ->
            TraceId = learn_utils:new_id(),
            Fun = fun(Msg, Knowledge) ->
                      Reply = ask(Agent, with_knowledge(Msg, Knowledge), Thread),
                      %% the smaller model answered: the run is not learning material
                      case get(eagent_model_fallback) of
                          M when is_binary(M) -> learn_engine:annotate(engine(), TraceId, #{model_fallback => M});
                          _ -> ok
                      end,
                      Reply
                  end,
            erase(profile_runner_tool_calls),
            try learn_engine:trace_call(engine(), Fun, [Message],
                                             #{auto_inject => true, always_pass_knowledge => true,
                                               environment => Env#{path => deep},
                                               trace_id => TraceId}) of
                Reply ->
                    Calls = case erase(profile_runner_tool_calls) of undefined -> []; C -> C end,
                    judge_answer(ProfileId, TraceId, Reply, Calls),
                    {ok, Reply, Calls, TraceId}
            catch
                throw:{learn_skip, Reason} -> {error, Reason}
            end;
        {error, _} = Err ->
            Err
    end.

%% A fast run as a trace with the same environment, so the signal scores it
%% like any other run. Nothing is injected and no model is called.
trace_fast_run(ProcId, Message, Reply, Env) ->
    TraceId = learn_utils:new_id(),
    %% a replay that only reads cannot change the device: an observation, not
    %% judged by the device's health afterwards (a person's verdict still is)
    Observe = try fast_path:observes_only(ProcId) catch _:_ -> false end,
    _ = learn_engine:trace_call(engine(), fun(_Msg) -> Reply end, [Message],
                                     #{environment => Env#{path => fast, procedure => ProcId,
                                                           observe_only => Observe},
                                       trace_id => TraceId}),
    TraceId.

%% A person's verdict on one of the instance's runs (run_id from chat/3):
%% it becomes the run's outcome, final, whatever a signal says later.
%% Instances without metrics learn from this; procedures mature from it.
-spec feedback(binary(), binary(), boolean()) -> {ok, success | failure} | {error, term()}.
feedback(ProfileId, RunId, Helpful) ->
    feedback(ProfileId, RunId, Helpful, <<>>).

%% Note: what the person said is right ("correct_answer"), recorded as the
%% outcome's reasoning, which the learn cycle's analyzer reads.
-spec feedback(binary(), binary(), boolean(), binary()) -> {ok, success | failure} | {error, term()}.
feedback(ProfileId, RunId, Helpful, Note) when is_boolean(Helpful) ->
    case whereis(learn_store) of
        undefined -> {error, no_store};
        Store ->
            case learn_store:get_trace(Store, RunId) of
                #trace{environment = #{profile := ProfileId}} ->
                    Status = case Helpful of true -> success; false -> failure end,
                    Outcome = #outcome{status = Status, score = case Helpful of true -> 1.0; false -> 0.0 end,
                                       signal_source = <<"human_feedback">>,
                                       reasoning = verdict(Helpful, Note)},
                    case learn_deferred:finish(RunId, fun(_) -> Outcome end, #{human => true}) of
                        #outcome{} ->
                            maybe_learn(),
                            {ok, Status};
                        {error, _} = E -> E
                    end;
                #trace{} -> {error, not_this_instance};
                _ -> {error, unknown_run}
            end
    end.

%% success | failure | partial once scored; pending while the signal waits;
%% unknown for a trace this node does not have.
-spec trace_outcome(binary()) -> success | failure | partial | pending | unknown.
trace_outcome(TraceId) ->
    case whereis(learn_store) of
        undefined -> unknown;
        Store ->
            case learn_store:get_trace(Store, TraceId) of
                #trace{outcome = #outcome{status = S}} = T ->
                    case learn_signal:is_pending(T) of
                        true  -> pending;
                        false -> S
                    end;
                _ -> unknown
            end
    end.

-spec learn() -> #learning_report{}.
learn() ->
    learn:learn(engine()).

-spec status() -> #engine_status{}.
status() ->
    learn:status(engine()).

status_map() ->
    S = status(),
    #{knowledge_active => S#engine_status.knowledge_active,
      knowledge_candidate => S#engine_status.knowledge_candidate,
      knowledge_deprecated => S#engine_status.knowledge_deprecated,
      traces_total => S#engine_status.traces_total,
      traces_success => S#engine_status.traces_success,
      traces_failure => S#engine_status.traces_failure,
      traces_partial => S#engine_status.traces_partial,
      traces_unanalyzed => S#engine_status.traces_unanalyzed,
      avg_effectiveness => S#engine_status.avg_effectiveness}.

%% The learned rules' measured effect: runs that got rules against control
%% runs that would have got some (learn_engine:injection_lift/1).
lift_map() ->
    L = learn_engine:injection_lift(engine()),
    #{treatment_avg => L#lift_report.treatment_avg, control_avg => L#lift_report.control_avg,
      lift => L#lift_report.lift, significant => L#lift_report.significant,
      treatment_count => L#lift_report.treatment_count, control_count => L#lift_report.control_count}.

learn_map() ->
    R = learn(),
    #{traces_analyzed => R#learning_report.traces_analyzed,
      candidates_generated => R#learning_report.candidates_generated,
      candidates_promoted => R#learning_report.candidates_promoted,
      candidates_unsaved => R#learning_report.candidates_unsaved,
      candidates_rejected => R#learning_report.candidates_rejected,
      knowledge_deprecated => R#learning_report.knowledge_deprecated,
      duration_ms => R#learning_report.duration_ms}.

%% The running engine, started on first use.
-spec engine() -> pid().
engine() ->
    case whereis(?ENGINE) of
        undefined ->
            case learn_sup:start_engine(engine_config()) of
                {ok, Pid} ->
                    %% traces restored from disk may still be waiting for a score
                    case learn_metrics_signal:resume_pending() of
                        0 -> ok;
                        N -> logger:info("[profile_runner] resumed ~p pending run(s)", [N])
                    end,
                    _ = retire_orphan_rules(),
                    Pid;
                {error, {already_started, Pid}} -> Pid;
                {error, already_present} ->
                    %% a previous engine child stopped; restart it
                    _ = supervisor:restart_child(learn_sup, learn_engine),
                    whereis(?ENGINE)
            end;
        Pid ->
            Pid
    end.

verdict(_, Note) when not is_binary(Note); Note =:= <<>> -> <<"verdict given by a person">>;
verdict(true, Note) -> <<"a person confirmed this answer: ", Note/binary>>;
verdict(false, Note) -> <<"a person marked this answer wrong; the correct answer is: ", Note/binary>>.

%% The learned rules a request to an instance gets (<<>> when none, or no
%% engine), as the deep path adds them; the golden set asks with them too.
-spec knowledge_for(binary(), binary()) -> binary().
knowledge_for(ProfileId, Message) ->
    case whereis(?ENGINE) of
        undefined -> <<>>;
        _ ->
            try learn_kstore_injector:inject(Message, whereis(learn_store), #{profile => ProfileId}) of
                #injection_result{system_prompt_additions = T} when is_binary(T) -> T;
                _ -> <<>>
            catch _:_ -> <<>>
            end
    end.

%% The rules learned for an instance (tagged with it), newest first, as plain
%% maps: what an owner sees and decides on (GET /api/v1/instances/:id/rules).
-spec rules_of(binary()) -> [map()].
rules_of(Inst) ->
    case whereis(learn_store) of
        undefined -> [];
        Store ->
            Tag = <<"instance:", Inst/binary>>,
            Items = lists:append([learn_store:list_all(Store, St) || St <- [<<"active">>, <<"candidate">>, <<"deprecated">>]]),
            Mine = [I || I <- Items, lists:member(Tag, I#knowledge_item.tags)],
            [rule_map(I) || I <- lists:sort(fun(A, B) -> A#knowledge_item.created_at >= B#knowledge_item.created_at end, Mine)]
    end.

%% An owner approves (active) or retires (deprecated) one of its instance's rules.
-spec set_rule_status(binary(), binary(), binary()) -> {ok, map()} | not_found | {error, term()}.
set_rule_status(Inst, RuleId, Status) when Status =:= <<"active">>; Status =:= <<"deprecated">> ->
    Store = whereis(learn_store),
    Tag = <<"instance:", Inst/binary>>,
    case Store =/= undefined andalso catch learn_store:get_item(Store, RuleId) of
        #knowledge_item{tags = Tags} = I ->
            case lists:member(Tag, Tags) of
                false -> not_found;
                true ->
                    _ = case Status of
                        <<"deprecated">> -> learn_store:deprecate(Store, RuleId, <<"retired by the owner">>);
                        <<"active">> -> learn_store:update_item(Store, I#knowledge_item{status = active})
                    end,
                    {ok, rule_map(learn_store:get_item(Store, RuleId))}
            end;
        _ -> not_found
    end;
set_rule_status(_, _, _) ->
    {error, {invalid, <<"status">>, <<"active or deprecated">>}}.

rule_map(#knowledge_item{} = I) ->
    #{id => I#knowledge_item.item_id, type => I#knowledge_item.fix_type,
      content => I#knowledge_item.content, applies_when => I#knowledge_item.applies_when,
      status => I#knowledge_item.status, created_at => I#knowledge_item.created_at,
      times_used => I#knowledge_item.times_injected,
      success_rate => case I#knowledge_item.times_injected of 0 -> null; _ -> I#knowledge_item.effectiveness_rate end,
      validation_improvement => null_if_undefined(I#knowledge_item.validation_improvement),
      source_runs => I#knowledge_item.source_trace_ids}.

null_if_undefined(undefined) -> null;
null_if_undefined(V) -> V.

%% An instance was deleted: the rules learned only for it are deprecated
%% (rules shared with instances that remain stay).
-spec forget_instance(binary()) -> non_neg_integer().
forget_instance(Id) ->
    retire_rules(fun(Insts) -> Insts =:= [Id] end, <<"instance deleted">>).

%% Rules whose instances no longer exist (deleted before forget_instance/1
%% existed), deprecated; at the engine's start.
-spec retire_orphan_rules() -> non_neg_integer().
retire_orphan_rules() ->
    Gone = fun(Insts) ->
               Insts =/= [] andalso
               lists:all(fun(I) -> not is_tuple(catch_profile(I)) end, Insts)
           end,
    retire_rules(Gone, <<"instance deleted">>).

catch_profile(I) ->
    case catch device_profiles:get_profile(I) of
        {ok, P} -> {ok, P};
        _ -> none
    end.

retire_rules(Match, Why) ->
    case whereis(learn_store) of
        undefined -> 0;
        Store ->
            Ids = [Item#knowledge_item.item_id
                   || Item <- learn_store:list_all(Store, <<"active">>),
                      Match([T || <<"instance:", T/binary>> <- Item#knowledge_item.tags])],
            [catch learn_store:deprecate(Store, Id, Why) || Id <- Ids],
            case Ids of
                [] -> ok;
                _ -> logger:notice("[profile_runner] ~b learned rule(s) deprecated: ~s", [length(Ids), Why])
            end,
            length(Ids)
    end.

%% Learned rules go in front of the user's message, clearly separated.
-spec with_knowledge(binary(), binary()) -> binary().
with_knowledge(Msg, <<>>) -> Msg;
with_knowledge(Msg, Knowledge) ->
    <<"[Rules learned from earlier work on this target]\n", Knowledge/binary,
      "\n[Request]\n", Msg/binary>>.

%% -- Internal -----------------------------------------------------------------

%% A model failure or a crashed agent says nothing about the learned rules:
%% skip the trace rather than record it as a failure.
%% Thread: whose conversation it continues (eagent_chat:thread/1).
ask(Agent, Input, Thread) ->
    case catch agent_instance:execute(Agent, #{action => <<"chat">>, message => Input, thread => Thread,
                                               chain => eagent_owners:chain(), work => eagent_chat:work()},
                                      eagent_chat:timeout()) of
        {'EXIT', Why} -> throw({learn_skip, {agent_failed, Why}});
        {ok, #{message := <<>>}} -> throw({learn_skip, {model_call_failed, empty_answer}});
        {ok, #{message := R} = Resp} ->
            %% the tools the answer used: fast_path may learn a procedure from them
            put(profile_runner_tool_calls, maps:get(tool_calls, Resp, [])),
            eagent_chat:note_fallback(Resp),
            to_bin(R);
        {ok, R} when is_binary(R) -> R;
        {ok, Other} -> to_bin(io_lib:format("~p", [Other]));
        {error, Reason} -> throw({learn_skip, {model_call_failed, Reason}})
    end.

engine_config() ->
    Cfg = learn_llm_cfg:get_all(),
    #engine_config{
        name          = ?ENGINE,
        model         = maps:get(model, Cfg),
        vllm_base_url = maps:get(chat_url, Cfg),
        vllm_api_key  = maps:get(api_key, Cfg),
        signal_mod    = learn_metrics_signal,
        validator_mod = application:get_env(learn, profile_validator, learn_golden_validator),
        control_percentage = control_pct()
    }.

control_pct() ->
    case string:to_float(os:getenv("EAGENT_LEARN_CONTROL_PCT", "0.1")) of
        {F, _} when is_float(F), F >= 0.0, F =< 0.5 -> F;
        _ -> case string:to_integer(os:getenv("EAGENT_LEARN_CONTROL_PCT", "")) of
                 {0, _} -> 0.0;
                 _ -> 0.1
             end
    end.

%% A run's final outcome came in: its procedures' maturity now (not at their
%% next match: in production the median time to trusted was 5.4 hours), then
%% a learn cycle if enough runs wait.
settled(ProfileId) ->
    _ = catch fast_path:refresh_instance(ProfileId),
    maybe_learn().

%% A read-only answer changes nothing on the device, so what the device does
%% next says nothing about it: it is judged by the answer itself, at once
%% (it read what it states; it stated values it did not read; it cited the
%% documentation it used). The metrics' later verdict does not replace it.
judge_answer(ProfileId, TraceId, Reply, Calls) when is_binary(Reply), Calls =/= [] ->
    ReadOnly = lists:all(fun(#{tool := T, args := A}) ->
                             catch fast_path:read_only(#{<<"tool">> => T, <<"args">> => A}) =:= true;
                            (_) -> false
                         end, Calls),
    case ReadOnly andalso catch device_profiles:get_profile(ProfileId) of
        {ok, P} ->
            case answer_outcome(Reply, Calls, P) of
                none -> ok;
                Outcome ->
                    _ = spawn(fun() -> _ = learn_deferred:finish(TraceId, fun(_) -> Outcome end,
                                                                 #{on_done => fun(_) -> settled(ProfileId) end}) end),
                    ok
            end;
        _ -> ok
    end;
judge_answer(_, _, _, _) ->
    ok.

%% The outcome of a read-only answer from eagent_quality's signals, or none
%% (nothing to judge it by: the device's metrics decide, as before).
-spec answer_outcome(binary(), [map()], map()) -> #outcome{} | none.
answer_outcome(Reply, Calls, P) ->
    O = fun(St, Sc, Why) -> #outcome{status = St, score = Sc, signal_source = <<"answer_quality">>, reasoning = Why} end,
    case catch eagent_quality:signals(Reply, Calls, P) of
        #{unfounded_value := true} -> O(?OUTCOME_FAILURE, 0.1, <<"it stated values it had not read">>);
        #{read_data := true, said_unknown := true} -> O(?OUTCOME_PARTIAL, 0.5, <<"it read the target but said it doesn't know">>);
        #{read_data := true} -> O(?OUTCOME_SUCCESS, 0.9, <<"it read the values it states">>);
        #{used_docs := true, cited_source := true} -> O(?OUTCOME_SUCCESS, 0.8, <<"it cited the documentation it used">>);
        #{used_docs := true} -> O(?OUTCOME_PARTIAL, 0.5, <<"it used the documentation without naming a source">>);
        _ -> none
    end.

%% One learn cycle at a time: the learner registers a name, so a second
%% spawn while one runs just exits. Never starts an engine by itself.
maybe_learn() ->
    %% Checked in its own process: asking the engine for its status waits while
    %% a learn cycle runs there (model calls), and a run must never wait for it.
    case whereis(?ENGINE) =/= undefined andalso whereis(?LEARNER) =:= undefined of
        true  -> _ = spawn(fun check_and_learn/0), ok;
        false -> ok
    end.

%% Runs that settle while a cycle runs are not lost: after a cycle the
%% learner gives up its name, then checks again (a trigger from then on
%% starts its own check), and runs another cycle if enough are waiting.
check_and_learn() ->
    Threshold = application:get_env(learn, profile_learn_threshold, 10),
    case catch (status())#engine_status.traces_unanalyzed of
        N when is_integer(N), N >= Threshold ->
            try register(?LEARNER, self()) of
                true ->
                    Report = try learn() after unregister(?LEARNER) end,
                    logger:info("[profile_runner] learn cycle: ~p traces analysed, ~p candidates, ~p promoted, ~p rejected",
                                [Report#learning_report.traces_analyzed,
                                 Report#learning_report.candidates_generated,
                                 Report#learning_report.candidates_promoted,
                                 Report#learning_report.candidates_rejected]),
                    case Report#learning_report.traces_analyzed of
                        0 -> ok;                              %% nothing more to do now
                        _ -> check_and_learn()
                    end
            catch error:badarg -> ok                          %% one already runs
            end;
        _ ->
            ok
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(L) -> unicode:characters_to_binary(L).
