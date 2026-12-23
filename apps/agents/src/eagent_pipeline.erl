%% eagent_pipeline.erl
%% One request to an eagent instance (a device profile) through the 8 phases
%% of STEM's cognitive pipeline, built from the instance's own parts:
%%
%%   1 perceive     the request in the instance's terms: its normalised form,
%%                  the numbers and the profile's metrics it mentions
%%   2 adapt        how to handle it: fast path allowed?, similarity needed,
%%                  fast writes allowed?, who asks
%%   3 skill_match  a learned procedure that may run now (fast_path)
%%   4 reason       skipped for a procedure; else the model (deep path), or,
%%                  when the model cannot be asked, a prepared explanation
%%                  (template path, eagent_explain)
%%   5 plan         the procedure's steps, or the tool calls the model chose
%%   6 execute      replaying the steps, or the model's tool calls; a
%%                  replay that fails or finds an abnormal value escalates
%%                  to the model (phases 4-6 again)
%%   7 learn        a procedure's use is counted (and its run traced, for
%%                  its maturity); a model answer may become a procedure
%%   8 respond      the reply
%%
%% Routine requests therefore never reach the model; the model is for what
%% needs thinking. Without a model (deep answers {error, {no_model, Why}}),
%% the run ends on the template path: a filled explanation of what the
%% replay read and what to check, never a guess. A failed model call does too
%% where the product asks for it (agents app env template_on_model_failure,
%% default false: an error, as before). A quota refusal stays an error.
%%
%%   {ok, #{reply := R, path := fast | deep | template}} =
%%       eagent_pipeline:run(<<"pump-x200">>, <<"pressure now?">>, #{deep => DeepFun})
%%
%% Opts:
%%   deep      required: fun(Message) -> {ok, Reply, ToolCalls, TraceId | undefined}
%%             | {error, Reason}. Asks the instance's agent (the model);
%%             ToolCalls as agent_instance returns them.
%%   on_fast   fun(ProcId, Message, Reply) -> TraceId | undefined: trace a
%%             fast run (agentlearn) so its outcome counts for the procedure
%%   mode      auto (default) | deep (skip the fast path) | monitor (fast path
%%             only: without a runnable procedure the run stops, path skipped,
%%             no model; a replay that finds something abnormal still
%%             escalates to the model, which is the point)
%%   requester who asks (binary), kept in the trace
%%   notify    pid receiving {pipeline_event, phase_start | phase_done |
%%             response, Data}, as from stem_agent
%%   agent_id  for STEM's status tracker (default <<"profile-", Id>>)
%%
%% Result: #{reply, path, procedure, escalated (why the fast path gave way),
%% learned, run_id (the run's trace, for feedback), phase_trace,
%% duration_ms, agent_id}; null where there is none. The template path adds
%% template => #{key, source, cause} (cause: no_model | model_failed) and,
%% after a failed model call, model_error.
-module(eagent_pipeline).

-export([run/3]).

-spec run(binary(), binary(), map()) -> {ok, map()} | {error, term()}.
run(ProfileId, Message, Opts) ->
    case catch device_profiles:get_profile(ProfileId) of
        {ok, Profile} -> run_profile(Profile, Message, Opts);
        _             -> {error, not_found}
    end.

run_profile(#{<<"id">> := Id} = P, Message, Opts) ->
    %% the Caller Profiler learns from every request it profiles (asynchronous)
    _ = catch eagent_callers:observe(eagent_callers:caller(Opts), Message, #{}),
    erase(eagent_model_fallback),       %% set by eagent_chat when the smaller model answers
    Start = erlang:monotonic_time(millisecond),
    Ctx0 = #{profile => P, message => Message, opts => Opts, trace => [],
             task_id => task_id(),
             agent_id => maps:get(agent_id, Opts, <<"profile-", Id/binary>>)},
    Ctx1 = phase(perceive, Ctx0, fun perceive/1),
    Ctx2 = phase(adapt, Ctx1, fun adapt/1),
    Ctx3 = phase(skill_match, Ctx2, fun skill_match/1),
    case {maps:get(procedure, Ctx3, undefined), maps:get(mode, Ctx3)} of
        {undefined, monitor} -> skipped(Ctx3, Start);
        {undefined, _}       -> deep(Ctx3, Start, undefined);
        {Proc, _}            -> fast(Ctx3#{procedure := Proc}, Start)
    end.

%% -- Paths --------------------------------------------------------------------

%% Monitor mode without a runnable procedure: nothing to replay, and a
%% routine check never calls the model just to be answered.
skipped(#{trace := Trace, agent_id := AgentId} = Ctx, Start) ->
    Why = case [D || #{phase := skill_match, data := D} <- Trace] of
        [#{why := W} | _] -> W;
        _ -> <<"no procedure">>
    end,
    emit(maps:get(opts, Ctx), AgentId, response, #{content => null, skipped => true, task_id => maps:get(task_id, Ctx)}),
    {ok, #{reply => null, path => skipped, why => Why, agent_id => AgentId,
           procedure => null, escalated => null, learned => null, run_id => null,
           phase_trace => lists:reverse(maps:get(trace, Ctx)),
           duration_ms => erlang:monotonic_time(millisecond) - Start}}.

fast(Ctx0, Start) ->
    #{procedure := #{<<"id">> := ProcId} = Proc, profile := P} = Ctx0,
    Ctx1 = phase(reason, Ctx0, fun(C) ->
               {#{model => false, using => ProcId, kind => maps:get(<<"kind">>, Proc)}, C} end),
    Ctx2 = phase(plan, Ctx1, fun(C) ->
               {#{source => procedure,
                  steps => [maps:get(<<"tool">>, S) || S <- maps:get(<<"steps">>, Proc, [])]}, C} end),
    Ctx3 = phase(execute, Ctx2, fun(C) ->
               case fast_path:replay(Proc, P) of
                   {ok, Reply, Steps} ->
                       {#{steps => step_summary(Steps)}, C#{reply => Reply}};
                   {escalate, Why, Steps} ->
                       {#{steps => step_summary(Steps), escalate => fmt(Why)},
                        C#{escalated => Why, replay_steps => Steps}}
               end
           end),
    case Ctx3 of
        #{escalated := Why} ->
            deep(maps:remove(escalated, Ctx3), Start, Why);
        #{reply := Reply} ->
            Ctx4 = phase(learn, Ctx3, fun(C) ->
                       #{trace_id := T} = Data = learn_fast(ProcId, Reply, C),
                       {Data, C#{trace_id => T}}
                   end),
            finish(Ctx4, Start, fast, undefined, undefined)
    end.

deep(Ctx0, Start, Escalated) ->
    #{message := Message, opts := Opts, profile := #{<<"id">> := Id} = P} = Ctx0,
    Deep = quota(Opts, maps:get(deep, Opts)),
    %% a hand-over says what the replay found, so the model looks at the
    %% target now instead of repeating an earlier answer from its history
    ToModel = case Escalated of
        undefined -> Message;
        Why -> <<(escalation_note(Why, P))/binary, "\n\n", Message/binary>>
    end,
    %% the agent reasons with the strategy adapt chose, and the caller's
    %% behaviour parameters (eagent_chat's work)
    Strategy = maps:get(strategy, Ctx0, cot),
    put(eagent_work, maps:merge(eagent_chat:work(), #{strategy => Strategy, params => maps:get(params, Ctx0, #{})})),
    Ctx1 = phase(reason, Ctx0, fun(C) ->
               case reread(Deep(ToModel), Deep, ToModel, P) of
                   {{ok, Reply, Calls, TraceId}, Reread} ->
                       logger:update_process_metadata(#{run_id => TraceId}),
                       {maps:merge(#{model => true, strategy => Strategy, trace_id => null_if_undefined(TraceId)}, Reread),
                        C#{reply => Reply, calls => Calls, trace_id => TraceId}};
                   {{error, {no_model, NoModel}}, _} ->
                       {#{model => false, no_model => NoModel}, C#{template => {no_model, NoModel}}};
                   {{error, {quota_exceeded, _, _, _} = Reason}, _} ->
                       {#{model => true, error => fmt(Reason)}, C#{error => Reason}};
                   {{error, Reason}, _} ->
                       %% a failed call: an error, as before, unless the product
                       %% asks for the prepared explanation (template_on_model_failure)
                       case application:get_env(agents, template_on_model_failure, false) of
                           true ->
                               {#{model => true, error => fmt(Reason), fallback => template},
                                C#{template => {model_failed, Reason}}};
                           false ->
                               {#{model => true, error => fmt(Reason)}, C#{error => Reason}}
                       end
               end
           end),
    case Ctx1 of
        #{template := Cause} ->
            template(Ctx1, Start, Escalated, Cause);
        #{error := Reason} ->
            record(Ctx1, Start, deep, Escalated, undefined, true),
            %% so STEM's tracker (and a notify pid) don't show it running forever
            emit(Opts, maps:get(agent_id, Ctx1), error, #{error => fmt(Reason), task_id => maps:get(task_id, Ctx1)}),
            {error, Reason};
        #{reply := Reply, calls := Calls, trace_id := TraceId} ->
            Ctx2 = phase(plan, Ctx1, fun(C) ->
                       {#{source => model, steps => [T || #{tool := T} <- Calls]}, C} end),
            Ctx3 = phase(execute, Ctx2, fun(C) -> {#{steps => step_summary(Calls)}, C} end),
            Ctx4 = phase(learn, Ctx3, fun(C) ->
                       Learned = case {public(Opts), one_off(Opts), golden(Opts), is_binary(get(eagent_model_fallback))} of
                           %% a public chat's question: anyone may ask, nothing is learned
                           {true, _, _, _} -> {skipped, public_request};
                           %% a monitoring analysis is a one-off text: nothing to learn
                           {_, true, _, _} -> {skipped, monitoring_analysis};
                           %% an evaluation run checks, it does not teach
                           {_, _, true, _} -> {skipped, golden_run};
                           %% the smaller fallback model answered: not the
                           %% instance's own way of doing it
                           {_, _, _, true} -> {skipped, fallback_model};
                           _ ->
                               try fast_path:learn(Id, Message, Reply, Calls, TraceId)
                               catch E:R -> {skipped, {procedures_unavailable, E, R}}
                               end
                       end,
                       {#{procedure => learned_text(Learned)}, C#{learned => Learned}}
                   end),
            finish(Ctx4#{procedure => undefined}, Start, deep, Escalated,
                   maps:get(learned, Ctx4, undefined))
    end.

%% No model to ask (or its call failed): a prepared explanation instead
%% (eagent_explain), with what the replay read, if it got that far.
template(Ctx0, Start, Escalated, Cause) ->
    #{message := Message, profile := P} = Ctx0,
    Proc = maps:get(procedure, Ctx0, undefined),
    Situation = case Escalated of
        undefined -> no_procedure;
        Why -> {escalated, Why, Proc}
    end,
    Readings = try fast_path:readings(maps:get(replay_steps, Ctx0, [])) catch _:_ -> [] end,
    #{reply := Reply, key := Key, source := Source} =
        eagent_explain:explain(P, Message, Situation, #{cause => Cause, readings => Readings}),
    Ctx1 = phase(plan, Ctx0, fun(C) -> {#{source => template, key => Key, from => Source}, C} end),
    Ctx2 = phase(learn, Ctx1, fun(C) -> {#{skipped => <<"template answer">>}, C} end),
    Extra = #{template => #{key => Key, source => Source, cause => element(1, Cause)}},
    Extra1 = case Cause of
        {model_failed, R} -> Extra#{model_error => fmt(R)};
        _ -> Extra
    end,
    finish(Ctx2#{reply => Reply, extra => Extra1}, Start, template, Escalated, undefined).

finish(Ctx0, Start, Path, Escalated, Learned) ->
    Ctx = phase(respond, Ctx0, fun(C) -> {#{path => Path}, C} end),
    #{reply := Reply, trace := Trace, task_id := TaskId, agent_id := AgentId, opts := Opts} = Ctx,
    emit(Opts, AgentId, response, #{content => Reply, task_id => TaskId}),
    record(Ctx, Start, Path, Escalated, Learned, false),
    {ok, (maps:get(extra, Ctx, #{}))#{reply => Reply, path => Path, agent_id => AgentId,
           %% the run's trace (agentlearn): what feedback refers to
           run_id => null_if_undefined(maps:get(trace_id, Ctx, undefined)),
           %% the smaller model answered (the main one was busy), or null
           model_fallback => null_if_undefined(get(eagent_model_fallback)),
           procedure => case maps:get(procedure, Ctx, undefined) of
                            #{<<"id">> := PId} -> PId;
                            _ -> null
                        end,
           escalated => case Escalated of undefined -> null; W -> fmt(W) end,
           %% how the answer was founded (eagent_quality), e.g. for ask_owner
           quality => catch_quality(Ctx, maps:get(profile, Ctx), Trace),
           learned => case Learned of undefined -> null; L -> learned_text(L) end,
           phase_trace => lists:reverse(Trace),
           duration_ms => erlang:monotonic_time(millisecond) - Start}}.

%% -- Phases 1-3 ---------------------------------------------------------------

%% The metrics it mentions are what skill_match holds a learned procedure to
%% (fast_path: no procedure runs for a metric its example did not mention).
perceive(#{message := M, profile := P} = C) ->
    %% what the request is (eagent_strategy: intent, complexity), for the strategy
    Kind = eagent_strategy:perceive(M, P),
    {maps:merge(Kind, #{normalised => fast_path:normalise(M), numbers => fast_path:numbers(M),
                        metrics => fast_path:mentioned_metrics(M, P)}), C#{perception => Kind}}.

adapt(#{profile := P, opts := Opts} = C) ->
    Mode = case {maps:get(mode, Opts, auto), maps:get(<<"fast_path">>, P, true)} of
        {deep, _}    -> deep;
        {monitor, _} -> monitor;   %% fast path only, whatever the profile says
        {_, false}   -> deep;
        _            -> auto
    end,
    %% the caller's behaviour parameters (eagent_callers), and how the model is
    %% to reason if it is asked (the deep path): a depth of 4 or more makes a
    %% medium request reflexion, 1 makes reflexion chain-of-thought
    Perception = maps:get(perception, C, #{}),
    Caller = eagent_callers:caller(Opts),
    Params = catch_params(Caller, Perception),
    Strategy = deepen(eagent_strategy:select(Perception, P, maps:get(<<"tools">>, P, [])), Params, Perception, P),
    Plan = #{mode => Mode, threshold => fast_path:threshold(P),
             fast_writes => maps:get(<<"fast_path_writes">>, P, false) =:= true,
             requester => maps:get(requester, Opts, null), strategy => Strategy,
             caller => #{id => null_if_undefined(Caller), confidence => maps:get(confidence, Params, 0.0)},
             params => maps:without([structure, language, confidence], Params)},
    {Plan, C#{mode => Mode, strategy => Strategy, params => Params, caller => Caller}}.

catch_params(Caller, Perception) ->
    try eagent_callers:params(Caller, Perception)
    catch _:_ -> (eagent_callers:defaults())#{confidence => 0.0}
    end.

%% The strategy, adjusted by the reasoning depth, unless the profile fixed it.
deepen(S, Params, Perception, P) ->
    case {maps:get(<<"reasoning">>, P, <<"auto">>), maps:get(reasoning_depth, Params, 3), S} of
        {<<"auto">>, D, cot} when D >= 4 -> case maps:get(complexity, Perception, medium) of simple -> cot; _ -> reflexion end;
        {<<"auto">>, 1, reflexion} -> cot;
        _ -> S
    end.

skill_match(#{mode := deep} = C) ->
    {#{skipped => true}, C};
skill_match(#{profile := #{<<"id">> := Id} = P, message := M} = C) ->
    %% The fast path must never break a chat: without procedures, ask the model.
    try fast_path:candidates(Id, M, fast_path:threshold(P)) of
        Candidates ->
            case fast_path:select(Candidates, P, M) of
                {ok, Score, #{<<"id">> := PId} = Proc} ->
                    {#{matched => PId, score => Score, maturity => maps:get(<<"status">>, Proc),
                       candidates => length(Candidates)},
                     C#{procedure => Proc}};
                {none, Why} ->
                    {#{matched => false, why => fmt(Why), candidates => length(Candidates)}, C}
            end
    catch E:R ->
        logger:warning("[eagent_pipeline] procedures unavailable for ~s: ~p:~p", [Id, E, R]),
        {#{matched => false, why => <<"procedures unavailable">>}, C}
    end.

%% -- Phase 7 (fast) -----------------------------------------------------------

learn_fast(ProcId, _Reply, #{opts := #{requester := R}}) when R =:= <<"golden">>; R =:= <<"public">> ->
    %% an evaluation run: no use counted, nothing traced
    #{procedure => ProcId, uses => not_counted, trace_id => null};
learn_fast(ProcId, Reply, #{opts := Opts, message := M}) ->
    ok = fast_path:note_use(ProcId),
    TraceId = case maps:get(on_fast, Opts, undefined) of
        F when is_function(F, 3) ->
            try F(ProcId, M, Reply)
            catch E:R -> logger:warning("[eagent_pipeline] tracing a fast run failed: ~p:~p", [E, R]),
                         undefined
            end;
        _ -> undefined
    end,
    case TraceId of
        T when is_binary(T) -> ok = fast_path:record_fast_run(ProcId, T);
        _ -> ok
    end,
    #{procedure => ProcId, uses => counted, trace_id => null_if_undefined(TraceId)}.

%% -- Helpers ------------------------------------------------------------------

%% One row for the dashboard (eagent_stats); none for evaluation runs.
record(#{opts := #{requester := <<"golden">>}}, _Start, _Path, _Escalated, _Learned, _Error) ->
    ok;
record(#{profile := P, trace := Trace} = Ctx, Start, Path, Escalated, Learned, Error) ->
    ModelMs = case [Ms || #{phase := reason, ms := Ms, data := #{model := true}} <- Trace] of
        [M | _] -> M;          %% newest first
        []      -> null
    end,
    Proc = case maps:get(procedure, Ctx, undefined) of
        #{<<"id">> := PId} -> PId;
        _ -> null
    end,
    eagent_stats:record(#{
        instance => maps:get(<<"id">>, P), kind => maps:get(<<"kind">>, P, null),
        path => Path, escalated => Escalated =/= undefined,
        escalated_reason => escalation_reason(Escalated),
        duration_ms => erlang:monotonic_time(millisecond) - Start,
        model_ms => ModelMs, procedure => Proc,
        learned => case Learned of {L, _} -> L; _ -> null end,
        %% the procedure a model answer taught or confirmed again
        learned_procedure => case Learned of {learned, LId} -> LId; {merged, MId} -> MId; _ -> null end,
        run_id => null_if_undefined(maps:get(trace_id, Ctx, undefined)),
        model_fallback => null_if_undefined(get(eagent_model_fallback)),
        %% the request's wording up to its numbers, hashed: repeated requests
        %% (eagent_learning_report) without keeping the text
        request_key => request_key(maps:get(message, Ctx, <<>>)),
        %% who asked: <<"monitor">> for the instance's own checks
        requester => maps:get(requester, maps:get(opts, Ctx), null),
        error => Error,
        %% for the dashboard's "inside a request" view (recent runs only)
        message => clip(maps:get(message, Ctx, <<>>)),
        reply => case maps:get(reply, Ctx, null) of R when is_binary(R) -> clip(R); _ -> null end,
        %% how the answer was founded (eagent_quality): the model's calls, or
        %% the replayed procedure's steps
        quality => catch_quality(Ctx, P, Trace),
        trace => lists:reverse(Trace)}).

catch_quality(Ctx, P, Trace) ->
    Calls = case maps:get(calls, Ctx, undefined) of
        L when is_list(L) -> L;
        _ -> [#{tool => T} || #{phase := plan, data := #{steps := S}} <- Trace, T <- S]
    end,
    try eagent_quality:signals(maps:get(reply, Ctx, null), Calls, P)
    catch _:_ -> null
    end.

clip(B) when is_binary(B) ->
    case string:length(B) =< 400 of
        true -> B;
        false -> <<(unicode:characters_to_binary(string:slice(B, 0, 400)))/binary, "…"/utf8>>
    end;
clip(_) -> null.

request_key(M) when is_binary(M), M =/= <<>> ->
    binary:encode_hex(binary:part(crypto:hash(sha256, fast_path:template(fast_path:normalise(M))), 0, 8), lowercase);
request_key(_) -> null.

%% The monitor's own analysis requests (mode deep, requester monitor) are
%% built from this moment's values; they never come again.
one_off(Opts) ->
    maps:get(mode, Opts, auto) =:= deep andalso maps:get(requester, Opts, null) =:= <<"monitor">>.

%% An answer that states a live value it did not read in this request (it
%% came from earlier in the conversation, or nowhere) is asked for once
%% more, with the instruction to read first. Live, 2026-11-27: "7.6 bar"
%% from the conversation, no tool called, while the pressure was 4.1.
reread({ok, Reply, Calls, _} = First, Deep, ToModel, P) when is_binary(Reply) ->
    case catch eagent_quality:signals(Reply, Calls, P) of
        #{unfounded_value := true} ->
            Note = <<"[Your answer stated current values, but you read none in this request: values from "
                     "earlier in the conversation may be out of date. Read them now with your tools, then answer.]">>,
            case Deep(<<Note/binary, "\n\n", ToModel/binary>>) of
                {ok, _, _, _} = Second -> {Second, #{reread => <<"stated values it had not read">>}};
                _ -> {First, #{reread => <<"asked, failed">>}}
            end;
        _ -> {First, #{}}
    end;
reread(Other, _Deep, _ToModel, _P) ->
    {Other, #{}}.

%% A team's request that needs the model counts against its quota
%% (eagent_limits); past it, the model is not asked.
quota(#{client := Team}, Deep) when is_binary(Team) ->
    fun(Q) ->
        case eagent_limits:take(Team, model_calls) of
            ok -> Deep(Q);
            {limited, Retry, Limit} -> {error, {quota_exceeded, model_calls, Retry, Limit}}
        end
    end;
quota(_, Deep) ->
    Deep.

%% A public chat's request (public_handler): anyone may ask, so nothing is
%% learned from it (a procedure taught by strangers would answer the owner).
public(Opts) -> maps:get(requester, Opts, null) =:= <<"public">>.

%% An evaluation run (eagent_golden): it checks answers, it does not teach.
golden(Opts) -> maps:get(requester, Opts, null) =:= <<"golden">>.

%% What the model is told when the fast path hands a request over.
escalation_note({abnormal, #{metric := M, value := V} = A}, P) ->
    {Range, Unit} = case [R || #{<<"name">> := N} = R <- maps:get(<<"metrics">>, P, []), N =:= M] of
        [R] ->
            U = case maps:get(<<"unit">>, R, undefined) of undefined -> <<>>; U0 -> <<" ", U0/binary>> end,
            {[<<", outside its normal range ">>, range_text(R), U], U};
        _ -> {[], <<>>}
    end,
    Found = case A of
        #{now := Now} when is_number(Now) ->
            [M, <<" reached ">>, num(V), Unit, <<" in the window it read (it is ">>, num(Now), Unit, <<" now)">>];
        _ -> [M, <<" = ">>, num(V)]
    end,
    iolist_to_binary([<<"[A routine check of this request found ">>, Found, Range,
                      <<". Read the current values with your tools and explain what is going on; earlier "
                        "answers in this conversation may be out of date.]">>]);
escalation_note({step_failed, Tool, _}, _P) ->
    <<"[A routine check of this request failed at its ", (to_bin(Tool))/binary,
      " step. Find out with your tools; earlier answers in this conversation may be out of date.]">>;
escalation_note(_, _P) ->
    <<"[The routine answer to this request did not apply this time. Check the current state with your tools.]">>.

range_text(R) ->
    case {maps:get(<<"min">>, R, undefined), maps:get(<<"max">>, R, undefined)} of
        {undefined, Hi} -> [<<"at most ">>, num(Hi)];
        {Lo, undefined} -> [<<"at least ">>, num(Lo)];
        {Lo, Hi}        -> [num(Lo), <<" to ">>, num(Hi)]
    end.

num(N) when is_integer(N) -> integer_to_binary(N);
num(N) when is_float(N) -> float_to_binary(N, [{decimals, 3}, compact]);
num(N) -> to_bin(N).

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A);
to_bin(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

%% A short, stable label per reason the fast path gave way.
escalation_reason(undefined) -> null;
escalation_reason({abnormal, _}) -> <<"abnormal value">>;
escalation_reason({step_failed, _, _}) -> <<"step failed">>;
escalation_reason(_) -> <<"other">>.

%% Run one phase: emit start/done (as stem_agent does), time it, keep its
%% result in the trace.
phase(Name, #{opts := Opts, agent_id := AgentId, task_id := TaskId} = C, Fun) ->
    emit(Opts, AgentId, phase_start, #{phase => Name, task_id => TaskId}),
    T0 = erlang:monotonic_time(millisecond),
    {Result, C1} = Fun(C),
    Ms = erlang:monotonic_time(millisecond) - T0,
    emit(Opts, AgentId, phase_done, #{phase => Name, task_id => TaskId, result => Result}),
    C1#{trace := [#{phase => Name, ms => Ms, data => Result} | maps:get(trace, C1)]}.

emit(Opts, AgentId, Type, Data) ->
    case maps:get(notify, Opts, undefined) of
        Pid when is_pid(Pid) -> Pid ! {pipeline_event, Type, Data};
        _ -> ok
    end,
    case whereis(stem_status_tracker) of
        undefined -> ok;
        _ -> catch stem_status_tracker:record_event(AgentId, Type, Data)
    end,
    ok.

step_summary(Steps) ->
    [#{tool => T, ok => element(1, as_result(R)) =:= ok} || #{tool := T, result := R} <- Steps].

as_result({ok, _} = R) -> R;
as_result(R) -> {error, R}.

learned_text({learned, Id}) -> #{learned => Id};
learned_text({merged, Id})  -> #{merged => Id};
learned_text({skipped, W})  -> #{skipped => fmt(W)}.

null_if_undefined(undefined) -> null;
null_if_undefined(V) -> V.

task_id() ->
    binary:encode_hex(crypto:strong_rand_bytes(8), lowercase).

fmt(T) -> iolist_to_binary(io_lib:format("~0p", [T])).
