%% fast_path.erl
%% Procedures an eagent instance (a device profile) learned from its own
%% model answers, and how they are matched and replayed without a model.
%% eagent_pipeline calls these from its phases: skill_match (candidates/3,
%% select/3), plan + execute (replay/2), learn (learn/5, note_use/1).
%%
%% Kinds. A model answer whose tool calls all succeeded becomes a procedure
%% (procedure_store) of one of two kinds:
%%   steps   it read live data (device_metrics, device_api GET) or changed
%%           something (device_api writes): the calls are replayed and their
%%           fresh results shown;
%%   answer  it used no tools, or only the documentation
%%           (knowledge_base_retrieval): the answer itself is reused while
%%           younger than fast_path_answer_ttl_days.
%% Runs using any other tool are not learned, nor runs whose steps carry the
%% request's own text (a translation of this very message): they could
%% never be reused. Nor is an answer that states live values (one of the
%% instance's metrics by name, or a number with a metric's unit) without
%% having read them: the model took them from the conversation, and
%% replaying that text would repeat stale readings.
%%
%% Parameters. A repeated request adds its run to the existing procedure
%% instead of making a new one; so does the same request with other numbers
%% ("over the last 30 minutes" / "60 minutes": same template) and a run
%% whose steps differ only in incidental arguments (a metric's window or
%% sample limit, the wording of a question to another owner): steps are
%% compared by their signature. A number of the example that a step uses as
%% an argument is a slot: a request with another number in that place
%% replays the steps with it. Numbers that are not slots must stay the same.
%%
%% Maturity (STEM's skill lifecycle, judged by outcomes):
%%   progenitor  learned, not yet trusted: never runs without the model
%%   committed   `fast_path_min_confirmations` of the runs it was learned
%%               from scored success (agentlearn's outcome signal, outcome/1:
%%               a read-only answer is judged at once by what it read and
%%               stated, other runs by the device's metrics after a settle
%%               period), or approved with set_status/2: runs on the fast
%%               path. Checked when a procedure is learned or matched and
%%               whenever one of its runs' outcomes comes in.
%%   awaiting_approval  qualified, but its owner approves procedures
%%               (profile approval.procedures): waits for that decision
%%               (eagent_approvals), never runs meanwhile
%%   mature      committed, then `fast_path_mature_uses` fast runs without a
%%               failure
%%   retired     the answer it was learned from scored failure (at any
%%               stage), or apoptosis: a committed procedure's fast run scored failure,
%%               or a mature one's scored fast runs fell below 70% success
%%               (at least 3 scored); or retired with set_status/2
%%
%% Eligibility. A matched procedure runs only if committed or mature,
%% mentions the same numbers as its example ("set to 5" is not "set to 7"),
%% mentions no metric its example does not ("temperature now?" never runs
%% the procedure learned from "pressure now?", however similar the wording),
%% is fresh (answer), and only reads (steps) unless the profile allows fast
%% writes. Replay escalates to the model when a step fails or a metric is
%% outside its normal range in the profile, in any read (one metric, all of
%% them, samples, a device API's or MCP tool's JSON): the abnormal case is
%% what needs thinking. A spike that is over goes to the model once; after
%% that the fast answer reports it. A fast answer is the model's own learned
%% sentence with the values read now, when every number in it is clearly a
%% reading or a constant; else a routine listing. Without an embeddings
%% endpoint, similar requests are matched by the words they share.
%%
%% Seeds. A component template ships procedures ready to use (seed/2): they
%% go in as committed (or wait for the owner where the owner approves
%% procedures), so routine triage works before any model has answered and
%% without one. Each has a stable seed_id and a version: seeding again
%% installs a newer version and keeps the rest. What the owner decided by
%% hand stays: a seed the owner retired is never brought back, and a status
%% the owner set survives an upgrade. In a group of duplicates the seed is
%% the one kept (consolidate/1).
%%
%% Profile settings (all optional; device_profiles validates them):
%%   fast_path            false turns it off for the instance (default true)
%%   fast_path_threshold  similarity needed, 0..1 (default 0.92)
%%   fast_path_writes     true lets procedures that change the target run
%%                        without the model (default false)
%% agents app env: fast_path_threshold, fast_path_min_confirmations (1),
%%   fast_path_mature_uses (10), fast_path_answer_ttl_days (30).
-module(fast_path).

-export([candidates/3, select/3, replay/2, note_use/1, observes_only/1,
         learn/5, set_status/2, trust/2, record_fast_run/2, outcome/1, threshold/1]).
-export([consolidate/1, consolidate_all/0, adopt/3, seed/2, seed_proc_id/2, readings/1, refresh_instance/1, read_only/1]).
-export([observations/4, reply_template/4, fill_template/2, lexical_score/2, excursion_seen/2]).   %% for tests
-export([normalise/1, numbers/1, classify/1, render_step/3, maturity/3,
         template/1, signature/1, slots/2, fill/3, states_values/2, mentioned_metrics/2]).   %% pure, for tests

-define(READ_TOOLS, [<<"device_metrics">>, <<"knowledge_base_retrieval">>, <<"translate_de_en">>, <<"ask_owner">>,
                     <<"calculate">>]).
-define(FAST_STATUSES, [<<"committed">>, <<"mature">>]).
-define(MAX_TRACES, 20).

%% -- skill_match --------------------------------------------------------------

%% Procedures that may fit Message, best first, as [{Score, Procedure}]:
%% exact (normalised) matches score 1.0; similar ones come from the
%% instance's vector store and only when no exact match can run.
-spec candidates(binary(), binary(), float()) -> [{float(), map()}].
candidates(Inst, Message, Threshold) ->
    Norm = normalise(Message),
    %% the same request, or the same with other numbers (its template)
    Tpl = template(Norm),
    Exact = [{1.0, P} || P <- procedure_store:find_exact(Inst, Norm)] ++
            [{0.99, P} || #{<<"norm">> := N} = P <- procedure_store:list(Inst),
                          N =/= Norm, template(N) =:= Tpl],
    case [C || {_, #{<<"status">> := S}} = C <- Exact, lists:member(S, ?FAST_STATUSES)] of
        [] ->
            ExactIds = [Id || {_, #{<<"id">> := Id}} <- Exact],
            Similar = [C || {_, #{<<"id">> := Id}} = C <- similar(Inst, Message, Norm, Threshold),
                            not lists:member(Id, ExactIds)],
            Exact ++ Similar;
        Runnable ->
            Runnable
    end.

%% Similar requests: by meaning (the instance's vector store) when an
%% embeddings endpoint is configured; without one (the quickstart has none)
%% by the words they share, so "pressure now?" and "what's the pressure?"
%% still find each other. The guards in eligible/3 (same numbers, no other
%% metric) apply either way.
similar(Inst, Message, Norm, Threshold) ->
    case catch kb_embeddings:config() of
        {ok, _} -> procedure_store:find_similar(Inst, Message, Threshold);
        _ ->
            Min = application:get_env(agents, fast_path_lexical_threshold, 0.6),
            lists:reverse(lists:keysort(1, [{S, P} || #{<<"norm">> := N} = P <- procedure_store:list(Inst),
                                                      N =/= Norm, (S = lexical_score(Norm, N)) >= Min]))
    end.

%% Word overlap of two normalised requests (Jaccard), function words left
%% out, numbers as one word: 0..1.
-spec lexical_score(binary(), binary()) -> float().
lexical_score(A, B) ->
    WA = words(A), WB = words(B),
    case sets:size(sets:union(WA, WB)) of
        0 -> 0.0;
        U -> sets:size(sets:intersection(WA, WB)) / U
    end.

words(Norm) ->
    Stop = [<<"the">>, <<"a">>, <<"an">>, <<"is">>, <<"are">>, <<"what">>, <<"whats">>, <<"what's">>, <<"s">>,
            <<"of">>, <<"to">>, <<"in">>, <<"on">>, <<"at">>, <<"for">>, <<"me">>, <<"please">>, <<"tell">>,
            <<"show">>, <<"give">>, <<"can">>, <<"you">>, <<"how">>, <<"it">>, <<"its">>, <<"and">>, <<"currently">>],
    sets:from_list([W || W <- binary:split(template(Norm), <<" ">>, [global, trim_all]), not lists:member(W, Stop)],
                   [{version, 2}]).

%% The first candidate that may run now (maturity brought up to date from
%% the outcomes scored so far), or why none may.
-spec select([{float(), map()}], map(), binary()) ->
    {ok, float(), map()} | {none, term()}.
select(Candidates, Profile, Message) ->
    select(Candidates, Profile, Message, no_procedure).

select([], _Profile, _Message, Why) ->
    {none, Why};
select([{Score, Proc0} | Rest], Profile, Message, _Why) ->
    Proc = refresh(Proc0),
    case eligible(Proc, Profile, Message) of
        ok          -> {ok, Score, Proc};
        {ok, Proc1} -> {ok, Score, Proc1};      %% its slots filled from Message
        {no, Why}   -> select(Rest, Profile, Message, Why)
    end.

%% -- plan + execute + respond (fast) -----------------------------------------

%% Run a selected procedure. Steps: [#{tool, args, result}] as executed.
-spec replay(map(), map()) ->
    {ok, binary(), [map()]} | {escalate, term(), [map()]}.
replay(#{<<"kind">> := <<"answer">>, <<"answer">> := Answer}, _Profile) ->
    {ok, Answer, []};
replay(#{<<"kind">> := <<"steps">>, <<"steps">> := Steps} = Proc, #{<<"id">> := Id} = Profile) ->
    %% act for the instance, as its agent would (tools_mcp checks who asks)
    Prev = put(eagent_agent_id, <<"profile-", Id/binary>>),
    try replay_steps(Steps, Profile, [], [], Proc)
    after
        case Prev of undefined -> erase(eagent_agent_id); _ -> put(eagent_agent_id, Prev) end
    end.

%% What a replay read before it stopped: one line per step that answered
%% (the template path shows it, eagent_explain).
-spec readings([map()]) -> [binary()].
readings(Steps) ->
    [iolist_to_binary(render_step(T, A, decode(Raw))) || #{tool := T, args := A, result := {ok, Raw}} <- Steps].

replay_steps([], P, Lines, Done0, Proc) ->
    Done = lists:reverse(Done0),
    Notes = [N || {note, N} <- Lines],
    Rendered = [L || L <- Lines, not is_tuple(L)],
    %% the model's own sentence with this run's values (learned with the
    %% procedure), else the routine listing
    Natural = case maps:get(<<"reply_template">>, Proc, null) of
        T when is_list(T), T =/= [] ->
            fill_template(T, [decode(R) || #{result := {ok, R}} <- Done]);
        _ -> none
    end,
    Reply = case Natural of
        {ok, Text} -> iolist_to_binary([Text, [[<<" ">>, N] || N <- lists:reverse(Notes)]]);
        none ->
            iolist_to_binary([<<"Routine check of ">>, maps:get(<<"name">>, P),
                              <<" (learned procedure, no model used):">>,
                              [[<<"\n- ">>, L] || L <- lists:reverse(Rendered)],
                              [[<<"\n- ">>, N] || N <- lists:reverse(Notes)],
                              <<"\nEverything is within normal ranges now. Ask for an analysis "
                                "if you need more than these values.">>])
    end,
    {ok, Reply, Done};
replay_steps([#{<<"tool">> := Tool, <<"args">> := Args} | Rest], P, Lines, Done, Proc) ->
    Result = catch agent_tools:execute_tool(binary_to_existing_atom(Tool, utf8), Args),
    Step = #{tool => Tool, args => Args, result => Result},
    case Result of
        {ok, Raw} ->
            Decoded = decode(Raw),
            Line = render_step(Tool, Args, Decoded),
            case abnormal(Tool, Args, Decoded, P) of
                false ->
                    replay_steps(Rest, P, [Line | Lines], [Step | Done], Proc);
                {true, What} ->
                    {escalate, {abnormal, What}, lists:reverse([Step | Done])};
                {peak, #{metric := M, value := V, now := Now} = What} ->
                    %% a spike that is over: the model looks at it once; after
                    %% that the routine answer says it happened
                    Inst = maps:get(<<"id">>, P),
                    case excursion_seen(Inst, What) of
                        {true, At} ->
                            Note = iolist_to_binary([M, <<" peaked at ">>, num(V), unit_of(M, P), <<" in this window ">>,
                                                     <<"(looked into at ">>, time(At), <<"); it is ">>, num(Now),
                                                     unit_of(M, P), <<" now.">>]),
                            replay_steps(Rest, P, [{note, Note}, Line | Lines], [Step | Done], Proc);
                        false ->
                            note_excursion(Inst, What),
                            {escalate, {abnormal, What}, lists:reverse([Step | Done])}
                    end
            end;
        Other ->
            {escalate, {step_failed, Tool, Other}, lists:reverse([Step | Done])}
    end.

unit_of(M, P) ->
    case [U || #{<<"name">> := N, <<"unit">> := U} <- maps:get(<<"metrics">>, P, []), N =:= M, is_binary(U)] of
        [U | _] -> <<" ", U/binary>>;
        [] -> <<>>
    end.

%% A peak already handed over to the model: {true, When} | false. Kept per
%% instance and metric while the same peak is in the windows read.
-define(EXCURSIONS, fast_path_excursions).
-spec excursion_seen(binary(), map()) -> {true, integer()} | false.
excursion_seen(Inst, #{metric := M, value := V}) ->
    case catch ets:lookup(?EXCURSIONS, {Inst, M}) of
        [{_, #{peak := V0, at := At}}] when V0 == V -> {true, At};
        _ -> false
    end.

note_excursion(Inst, #{metric := M, value := V}) ->
    catch ets:insert(?EXCURSIONS, {{Inst, M}, #{peak => V, at => now_ms()}}),
    ok.

%% -- learn --------------------------------------------------------------------

-spec note_use(binary()) -> ok.
note_use(Id) ->
    Now = now_ms(),
    _ = procedure_store:update(Id, fun(Q) ->
            Q1 = Q#{<<"uses">> => maps:get(<<"uses">>, Q, 0) + 1, <<"last_used_at">> => Now},
            %% learning speed (eagent_stats): when it first answered locally
            case maps:is_key(<<"first_fast_at">>, Q) of
                true  -> Q1;
                false -> Q1#{<<"first_fast_at">> => Now}
            end
        end),
    ok.

%% After a model answer: learn it as a progenitor procedure if it qualifies.
%% ToolCalls as agent_instance returns them ([#{tool, args, result}]);
%% TraceId is the run's agentlearn trace, or undefined (approval needed).
-spec learn(binary(), binary(), binary(), [map()], binary() | undefined) ->
    {learned, binary()} | {merged, binary()} | {skipped, term()}.
learn(ProfileId, Message, Reply, ToolCalls, TraceId) ->
    R = learn1(ProfileId, Message, Reply, ToolCalls, TraceId),
    _ = consolidate(ProfileId),
    R.

learn1(ProfileId, Message, Reply, ToolCalls, TraceId) ->
    case claims_action_not_taken(Reply, ToolCalls) of
        true -> {skipped, claims_action_not_taken};
        false -> learn1a(ProfileId, Message, Reply, ToolCalls, TraceId)
    end.

%% An answer that reports an action this run did not take: it cites an approval
%% request none of its tool results produced, or says a change waits for
%% approval although the run made no write. The model took it from the
%% conversation (an earlier request's command); replaying it would keep
%% reporting a command that was never sent (satellite-swarm-eagents,
%% 2026-12-06: a satellite's agent answered 36 times "the burn is pending
%% approval appr_..." of a request decided long before, and those runs, whose
%% metrics stayed in range, were learned).
claims_action_not_taken(Reply, ToolCalls) when is_binary(Reply) ->
    Seen = term_to_binary(ToolCalls),
    Ids = case re:run(Reply, <<"appr_[0-9a-f]{6,}">>, [global, {capture, all, binary}]) of
        {match, M} -> [I || [I] <- M];
        nomatch -> []
    end,
    Unknown = [I || I <- Ids, binary:match(Seen, I) =:= nomatch],
    Claims = re:run(Reply, <<"(?i)pending (?:the )?(?:operator'?s? |owner'?s? )?approval|waits? for (?:the |your )?(?:operator|owner)">>) =/= nomatch,
    Unknown =/= [] orelse (Claims andalso not wrote(ToolCalls));
claims_action_not_taken(_, _) -> false.

wrote(ToolCalls) ->
    lists:any(fun(C) ->
                  B = term_to_binary(C),
                  binary:match(B, <<"device_api">>) =/= nomatch andalso
                      binary:match(B, [<<"POST">>, <<"PUT">>, <<"PATCH">>, <<"DELETE">>]) =/= nomatch
              end, ToolCalls).

learn1a(ProfileId, Message, Reply, ToolCalls, TraceId) ->
    case classify(ToolCalls) of
        {skip, Why} -> {skipped, Why};
        {answer, _} = A when is_binary(Reply) ->
            case states_values(Reply, metrics_of(ProfileId)) of
                true -> {skipped, live_values};
                false -> learn_kind(ProfileId, Message, Reply, A, TraceId)
            end;
        KS -> learn_kind(ProfileId, Message, Reply, KS, TraceId, ToolCalls)
    end.

learn_kind(ProfileId, Message, Reply, {Kind, Steps}, TraceId) ->
    learn_kind(ProfileId, Message, Reply, {Kind, Steps}, TraceId, []).

learn_kind(ProfileId, Message, Reply, {Kind, Steps}, TraceId, Calls) ->
    case request_specific(Steps, Message) of
        true  -> {skipped, request_specific};
        false ->
            Template = case {Kind, catch device_profiles:get_profile(ProfileId)} of
                {steps, {ok, P}} when is_binary(Reply) ->
                    catch_null(fun() -> reply_template(Reply, step_results(Steps, Calls), Message, P) end);
                _ -> null
            end,
            R = learn2(ProfileId, Message, Reply, atom_to_binary(Kind), Steps, TraceId, Template),
            %% its outcome may be final already (a read-only answer is judged
            %% at once): trust it now rather than at its next match
            _ = catch refresh_id(element(2, R)),
            R
    end.

catch_null(F) -> try F() catch _:_ -> null end.

refresh_id(Id) when is_binary(Id) ->
    case procedure_store:get(Id) of
        {ok, P} -> refresh(P);
        _ -> ok
    end;
refresh_id(_) -> ok.

%% Every procedure of an instance brought up to date (an outcome came in).
-spec refresh_instance(binary()) -> ok.
refresh_instance(Inst) ->
    [catch refresh(P) || #{<<"status">> := S} = P <- procedure_store:list(Inst),
                         lists:member(S, [<<"progenitor">>, <<"committed">>, <<"mature">>])],
    ok.

%% Each step's decoded result, from the model's calls: [{Tool, Args, Result}].
step_results(Steps, Calls) ->
    [{T, A, case [decode(R) || #{tool := T2, args := A2, result := {ok, R}} <- Calls, T2 =:= T, A2 =:= A] of
                [D | _] -> D;
                [] -> undefined
            end} || #{<<"tool">> := T, <<"args">> := A} <- Steps].

%% The same procedure: an answer to the same request, or steps with the same
%% signature for the same request up to its numbers (template).
learn2(ProfileId, Message, Reply, Kind, Steps, TraceId, Template) ->
    Norm = normalise(Message),
    Same = fun(#{<<"kind">> := K, <<"norm">> := N} = P) ->
               K =:= Kind andalso maps:get(<<"status">>, P, <<>>) =/= <<"retired">> andalso
               case Kind of
                   <<"answer">> -> N =:= Norm;
                   _ -> template(N) =:= template(Norm) andalso
                        signature(maps:get(<<"steps">>, P, [])) =:= signature(Steps)
               end
           end,
    case lists:filter(Same, procedure_store:list(ProfileId)) of
        [#{<<"id">> := Id} | _] ->
            _ = procedure_store:update(Id, fun(P) ->
                    P#{<<"source_traces">> => add_trace(TraceId, maps:get(<<"source_traces">>, P, [])),
                       <<"model_runs">> => maps:get(<<"model_runs">>, P, 1) + 1,
                       <<"answer">> => answer_of(Kind, Reply),
                       %% a run that gives no template (e.g. answered during a
                       %% spike) keeps the one learned before
                       <<"reply_template">> => case Template of
                                                   null -> maps:get(<<"reply_template">>, P, null);
                                                   _ -> Template
                                               end,
                       <<"updated_at">> => now_ms()}
                end),
            {merged, Id};
        [] ->
            Now = now_ms(),
            Id = new_id(),
            ok = procedure_store:put_procedure(#{
                <<"id">> => Id, <<"instance">> => ProfileId,
                <<"example">> => Message, <<"norm">> => Norm,
                <<"kind">> => Kind, <<"steps">> => Steps,
                <<"slots">> => slots(Message, Steps),
                <<"answer">> => answer_of(Kind, Reply),
                <<"reply_template">> => Template,
                <<"status">> => <<"progenitor">>, <<"reason">> => <<"learned from a model answer">>,
                <<"source_traces">> => add_trace(TraceId, []), <<"fast_traces">> => [],
                <<"model_runs">> => 1,
                <<"uses">> => 0, <<"created_at">> => Now, <<"updated_at">> => Now}),
            {learned, Id}
    end.

%% Does Text state a live value: a metric's name, or a number followed by a
%% metric's unit? Metrics as [{Name, Unit | undefined}].
-spec states_values(binary(), [{binary(), binary() | undefined}]) -> boolean().
states_values(Text, Metrics) ->
    Lower = string:lowercase(Text),
    lists:any(fun({Name, Unit}) ->
                  binary:match(Lower, string:lowercase(Name)) =/= nomatch orelse
                  (is_binary(Unit) andalso Unit =/= <<>> andalso
                   re:run(Lower, <<"\\d(?:[.,]\\d+)?\\s*", (re_escape(string:lowercase(Unit)))/binary, "(?![\\p{L}\\p{N}])">>,
                          [unicode, ucp]) =/= nomatch)
              end, Metrics).

re_escape(B) -> re:replace(B, <<"[\\\\^$.|?*+()\\[\\]{}-]">>, <<"\\\\&">>, [global, {return, binary}]).

%% The instance's metrics: its profile's (with units) and those it reports.
metrics_of(ProfileId) ->
    Profile = case catch device_profiles:get_profile(ProfileId) of
        {ok, P} -> [{N, maps:get(<<"unit">>, M, undefined)} || #{<<"name">> := N} = M <- maps:get(<<"metrics">>, P, []),
                                                              is_binary(N)];
        _ -> []
    end,
    Reported = [{M, undefined} || #{metric := M} <- catch_list(fun() -> device_metrics:list_metrics(ProfileId) end),
                                   is_binary(M)],
    Profile ++ Reported.

catch_list(F) -> try F() of L when is_list(L) -> L; _ -> [] catch _:_ -> [] end.

%% A step that carries a long piece of the request itself (e.g. the text to
%% translate) only fits this one request.
request_specific(Steps, Message) ->
    lists:any(fun(#{<<"args">> := A}) ->
                  lists:any(fun(V) -> is_binary(V) andalso string:length(V) >= 40
                                          andalso binary:match(Message, V) =/= nomatch end,
                            maps:values(A))
              end, Steps).

%% What a model run's tool calls make: {steps | answer, Steps} or {skip, Why}.
%% A failed call the model corrected (a later call to the same tool
%% succeeded) is its mistake, not a step: it is left out. A failure it did
%% not correct means the run's answer stands on missing data: not learned.
-spec classify([map()]) -> {steps | answer, [map()]} | {skip, term()}.
classify(Calls0) ->
    Calls = corrected(Calls0),
    Failed = [T || #{tool := T, result := R} <- Calls, not ok_result(R)],
    Unknown = [T || #{tool := T} <- Calls,
                    not lists:member(T, [<<"device_api">> | ?READ_TOOLS ++ eagent_ext:read_only_tools()]), not mcp_read_only(T)],
    Live = [#{<<"tool">> => T, <<"args">> => A}
            || #{tool := T, args := A} <- Calls, T =/= <<"knowledge_base_retrieval">>,
               T =/= <<"calculate">>],   %% arithmetic is redone in the answer, not replayed
    if
        Failed =/= []  -> {skip, {failed_tools, Failed}};
        Unknown =/= [] -> {skip, {unsupported_tools, lists:usort(Unknown)}};
        Live =:= []    -> {answer, []};
        true           -> {steps, dedup(Live)}
    end.

corrected([]) -> [];
corrected([#{tool := T, result := R} = C | Rest]) ->
    case not ok_result(R) andalso lists:any(fun(#{tool := T2, result := R2}) -> T2 =:= T andalso ok_result(R2) end, Rest) of
        true -> corrected(Rest);
        false -> [C | corrected(Rest)]
    end;
corrected([C | Rest]) -> [C | corrected(Rest)].

%% Approve (committed), retire or reset (progenitor) a procedure by hand.
-spec set_status(binary(), binary()) -> {ok, map()} | not_found | {error, term()}.
set_status(Id, Status) when Status =:= <<"committed">>; Status =:= <<"retired">>;
                            Status =:= <<"progenitor">> ->
    procedure_store:update(Id, fun(P) ->
        trusted_at(Status, P#{<<"status">> => Status, <<"reason">> => <<"set by hand">>,
                              <<"status_by">> => <<"owner">>, <<"updated_at">> => now_ms()})
    end);
set_status(_Id, _Status) ->
    {error, {invalid, <<"status">>, <<"committed, retired or progenitor">>}}.

%% Does replaying this procedure only look (an answer, or reads only)? Such
%% fast runs are observations: they cannot change the target, so the device's
%% health afterwards says nothing about them (learn_metrics_signal).
-spec observes_only(binary()) -> boolean().
observes_only(Id) ->
    case procedure_store:get(Id) of
        {ok, #{<<"kind">> := <<"answer">>}} -> true;
        {ok, #{<<"kind">> := <<"steps">>, <<"steps">> := Steps}} -> lists:all(fun read_only/1, Steps);
        _ -> false
    end.

%% A procedure qualified for the fast path: committed, or awaiting its
%% owner's approval when the owner approves procedures.
-spec trust(binary(), binary()) -> {ok, map()} | not_found.
trust(Id, Why) ->
    case procedure_store:get(Id) of
        {ok, #{<<"instance">> := Inst} = P} ->
            Approve = case catch device_profiles:get_profile(Inst) of
                {ok, Prof} -> maps:get(procedures, eagent_approvals:policy(Prof));
                _ -> false
            end,
            case Approve of
                false ->
                    procedure_store:update(Id, fun(Q) ->
                        trusted_at(<<"committed">>, Q#{<<"status">> => <<"committed">>, <<"reason">> => Why,
                                                      <<"updated_at">> => now_ms()})
                    end);
                true ->
                    _ = catch eagent_approvals:request(#{instance => Inst, kind => procedure, procedure => Id,
                                                         summary => <<"\"", (maps:get(<<"example">>, P))/binary, "\"">>}),
                    procedure_store:update(Id, fun(Q) ->
                        Q#{<<"status">> => <<"awaiting_approval">>,
                           <<"reason">> => <<Why/binary, "; waits for the owner's approval">>,
                           <<"updated_at">> => now_ms()}
                    end)
            end;
        not_found ->
            not_found
    end.

%% A fast run was traced: its outcome counts towards the procedure's maturity.
-spec record_fast_run(binary(), binary()) -> ok.
record_fast_run(ProcId, TraceId) ->
    _ = procedure_store:update(ProcId, fun(P) ->
            P#{<<"fast_traces">> => add_trace(TraceId, maps:get(<<"fast_traces">>, P, []))}
        end),
    ok.

%% The outcome of an agentlearn trace: success | failure | partial |
%% pending | unknown (unknown also without agentlearn in the node).
-spec outcome(binary()) -> atom().
outcome(TraceId) ->
    case eagent_chat:learning() of
        true  -> try learn_profile_runner:trace_outcome(TraceId) catch _:_ -> unknown end;
        false -> unknown
    end.

threshold(P) ->
    case maps:get(<<"fast_path_threshold">>, P, undefined) of
        T when is_number(T), T > 0, T =< 1 -> T;
        _ -> application:get_env(agents, fast_path_threshold, 0.92)
    end.

%% -- the model's sentence, for fast answers -----------------------------------

%% The model's reply with the numbers it read as slots, so a replay answers
%% in the model's own words with the values it reads now:
%% [Text | #{step, path, decimals}], or null when that can't be done safely:
%% a value was out of range when it was learned (the words may say so), or a
%% number is neither clearly from a read nor a constant (the request's, the
%% steps', the metrics' limits), or could be either.
-spec reply_template(binary(), [{binary(), map(), term()}], binary(), map()) -> [binary() | map()] | null.
reply_template(Reply, StepResults, Message, P) ->
    Abnormal = lists:any(fun({T, A, R}) -> R =/= undefined andalso abnormal(T, A, R, P) =/= false end, StepResults),
    case Abnormal orelse lists:any(fun({_, _, R}) -> R =:= undefined end, StepResults) of
        true -> null;
        false ->
            Constants = [binary_to_number(N) || N <- numbers(Message)] ++
                        [V || #{} = M <- maps:get(<<"metrics">>, P, []), K <- [<<"min">>, <<"max">>],
                              V <- [maps:get(K, M, undefined)], is_number(V)] ++
                        [V || {_, A, _} <- StepResults, V <- maps:values(A), is_number(V)],
            Read = [{I, Path, V} || {I, {_, _, R}} <- lists:zip(lists:seq(1, length(StepResults)), StepResults),
                                    {Path, V} <- walk(R, [])],
            case re:run(Reply, <<"(?<![\\p{L}\\p{N}_.])\\d+(?:\\.\\d+)?(?![\\p{N}])">>, [global, unicode, ucp]) of
                nomatch -> null;                          %% nothing to fill: a fixed answer is the routine one
                {match, Ms} -> template_parts(Reply, [Pos || [Pos] <- Ms], Constants, Read, 0, [])
            end
    end.

template_parts(Reply, [], _C, _R, At, Acc) ->
    Parts = lists:reverse([binary:part(Reply, At, byte_size(Reply) - At) | Acc]),
    case [X || X <- Parts, is_map(X)] of
        [] -> null;
        _ -> [X || X <- Parts, X =/= <<>>]
    end;
template_parts(Reply, [{S, L} | Rest], Constants, Read, At, Acc) ->
    Tok = binary:part(Reply, S, L),
    D = case binary:split(Tok, <<".">>) of [_, F] -> byte_size(F); _ -> 0 end,
    N = binary_to_number(Tok),
    Same = fun(V) -> is_number(V) andalso round_to(V, D) == N end,
    Before = string:lowercase(binary:part(Reply, max(0, S - 24), S - max(0, S - 24))),
    case {[X || {_, _, V} = X <- Read, Same(V)], lists:any(Same, Constants)} of
        {[], true} -> template_parts(Reply, Rest, Constants, Read, At, Acc);   %% a constant: stays as written
        {[], false} -> null;                                                   %% not from a read: can't refill
        {_, true} -> null;                                                     %% could be either: don't guess
        {Cands, false} ->
            {I, Path, _} = best_slot(Cands, Before),
            Slot = #{<<"step">> => I, <<"path">> => Path, <<"decimals">> => D},
            template_parts(Reply, Rest, Constants, Read, S + L,
                           [Slot, binary:part(Reply, At, S - At) | Acc])
    end.

%% Which read a number came from: the field the words before it name
%% ("max 4.6", "mean 4.2"), else the current value, else the latest sample.
best_slot(Cands, Before) ->
    Wanted = case [K || {Re, K} <- [{"max|highest|peak", <<"max">>}, {"min|lowest", <<"min">>},
                                    {"mean|average", <<"mean">>}],
                        re:run(Before, Re) =/= nomatch] of
        [K | _] -> [K];
        [] -> [<<"last">>, <<"last_value">>, <<"value">>]
    end,
    %% the newest element of a list (-1: samples come oldest first) is the
    %% value now; a fixed position would keep saying what it read when learned
    Rank = fun({_, Path, _}) ->
               Key = lists:last(Path),
               {case lists:member(Key, Wanted) of true -> 1; false -> 0 end,
                case lists:member(-1, Path) of true -> 1; false -> 0 end,
                lists:sum([X || X <- Path, is_integer(X), X >= 0])}
           end,
    hd(lists:sort(fun(A, B) -> Rank(A) >= Rank(B) end, Cands)).

walk(M, Path) when is_map(M) ->
    lists:append([walk(V, Path ++ [K]) || {K, V} <- lists:sort(maps:to_list(M))]);
walk(L, Path) when is_list(L) ->
    %% the last element is -1: "the newest", however long the list is later
    N = length(L),
    lists:append([walk(X, Path ++ [case I of _ when I =:= N - 1 -> -1; _ -> I end])
                  || {I, X} <- lists:zip(lists:seq(0, N - 1), L)]);
walk(N, Path) when is_number(N), Path =/= [] ->
    case lists:last(Path) of
        K when is_binary(K) -> case lists:member(K, [<<"ts">>, <<"last_ts">>, <<"first_ts">>, <<"window_ms">>, <<"at">>,
                                                     <<"count">>, <<"samples">>]) of
                                   true -> [];        %% times and counts: not the readings a reply states
                                   false -> [{Path, N}]
                               end;
        _ -> [{Path, N}]
    end;
walk(_, _) -> [].

round_to(V, 0) -> round(V);
round_to(V, D) -> F = math:pow(10, D), round(V * F) / F.

binary_to_number(B) ->
    try binary_to_integer(B) catch _:_ -> binary_to_float(B) end.

%% The template with this replay's reads: {ok, Text} | none.
-spec fill_template([binary() | map()], [term()]) -> {ok, binary()} | none.
fill_template(Parts, Results) ->
    try
        {ok, iolist_to_binary([case X of
                                   #{<<"step">> := I, <<"path">> := Path, <<"decimals">> := D} ->
                                       format_dec(at_path(lists:nth(I, Results), Path), D);
                                   T -> T
                               end || X <- Parts])}
    catch _:_ -> none
    end.

at_path(V, []) -> V;
at_path(M, [K | Rest]) when is_map(M) -> at_path(maps:get(K, M), Rest);
at_path(L, [-1 | Rest]) when is_list(L), L =/= [] -> at_path(lists:last(L), Rest);
at_path(L, [I | Rest]) when is_list(L), is_integer(I), I >= 0 -> at_path(lists:nth(I + 1, L), Rest).

format_dec(V, 0) when is_number(V) -> integer_to_binary(round(V));
format_dec(V, D) when is_number(V) -> float_to_binary(float(V), [{decimals, D}]).

%% -- Pure helpers -------------------------------------------------------------

%% The status a procedure should have now, from its status, the outcomes of
%% the runs it was learned from (Source) and of its fast runs (Fast), and
%% its use count: {NewStatus, Why} or none.
-spec maturity(map(), [atom()], [atom()]) -> {binary(), binary()} | none.
%% A run it was learned from scored failure: retired, whatever its stage. A
%% read-only answer is judged at once and its procedure may be trusted at
%% once; a person marking that answer wrong afterwards must still stop it
%% (until 2026-11-28 only the fast runs' outcomes counted once trusted, and
%% a procedure learned from a corrected answer kept answering without the
%% model).
maturity(#{<<"status">> := S} = P, Source, Fast)
  when S =:= <<"progenitor">>; S =:= <<"committed">>; S =:= <<"mature">> ->
    case lists:member(failure, Source) of
        true -> {<<"retired">>, <<"the answer it was learned from was scored wrong">>};
        false -> maturity1(S, P, Source, Fast)
    end;
maturity(_P, _Source, _Fast) ->
    none.

maturity1(<<"progenitor">>, _P, Source, _Fast) ->
    Needed = application:get_env(agents, fast_path_min_confirmations, 1),
    case length([S || S <- Source, S =:= success]) >= Needed of
        true  -> {<<"committed">>, <<"confirmed by the outcome signal">>};
        false -> none
    end;
maturity1(<<"committed">>, P, _Source, Fast) ->
    case lists:member(failure, Fast) of
        true -> {<<"retired">>, <<"apoptosis: a fast run scored failure">>};
        false ->
            case maps:get(<<"uses">>, P, 0) >= application:get_env(agents, fast_path_mature_uses, 10) of
                true  -> {<<"mature">>, <<"fast runs without a failure">>};
                false -> none
            end
    end;
maturity1(<<"mature">>, _P, _Source, Fast) ->
    Scored = [O || O <- Fast, O =:= success orelse O =:= failure],
    Good = length([O || O <- Scored, O =:= success]),
    case length(Scored) >= 3 andalso Good / length(Scored) < 0.7 of
        true  -> {<<"retired">>, <<"apoptosis: fast runs below 70% success">>};
        false -> none
    end.

%% Lowercase, punctuation to spaces (decimal points kept), single spaces.
-spec normalise(binary()) -> binary().
normalise(Text) ->
    Lower = string:lowercase(Text),
    Spaced = re:replace(Lower, <<"[^\\p{L}\\p{N}.]+|\\.(?!\\d)">>, <<" ">>,
                        [global, unicode, ucp, {return, binary}]),
    string:trim(re:replace(Spaced, <<" +">>, <<" ">>, [global, {return, binary}])).

%% The numbers a request mentions, sorted ("5,5" and "5.5" alike).
-spec numbers(binary()) -> [binary()].
numbers(Text) ->
    case re:run(Text, <<"\\d+(?:[.,]\\d+)?">>, [global, {capture, first, binary}]) of
        {match, Ms} -> lists:sort([binary:replace(M, <<",">>, <<".">>) || [M] <- Ms]);
        nomatch     -> []
    end.

%% One line per replayed step.
-spec render_step(binary(), map(), term()) -> iodata().
render_step(<<"device_metrics">>, _Args, #{<<"metric">> := M, <<"last">> := Last} = R) ->
    [M, <<": ">>, num(Last), <<" now; over the last ">>,
     integer_to_binary(maps:get(<<"window_ms">>, R, 0) div 60_000), <<" minutes: min ">>,
     num(maps:get(<<"min">>, R, 0)), <<", mean ">>, num(maps:get(<<"mean">>, R, 0)),
     <<", max ">>, num(maps:get(<<"max">>, R, 0)), <<" (">>,
     integer_to_binary(maps:get(<<"count">>, R, 0)), <<" samples)">>];
render_step(<<"device_metrics">>, _Args, #{<<"metric">> := M, <<"samples">> := S}) ->
    case S of
        [] -> [M, <<": no samples in the window">>];
        _  -> #{<<"value">> := V, <<"ts">> := T} = lists:last(S),
              [M, <<": ">>, num(V), <<" at ">>, time(T), <<" (">>,
               integer_to_binary(length(S)), <<" samples)">>]
    end;
%% several metrics in one read, each with its values: the whole device's
%% summary (each a metric's statistics, as one metric's summary above), or
%% list_metrics (each its latest value). A model may answer "what are the
%% values now" from either; the names alone told the operator nothing.
render_step(<<"device_metrics">>, Args, #{<<"metrics">> := Ms}) ->
    lists:join(<<"\n- ">>, [case M of
                                #{<<"metric">> := _, <<"last">> := _} ->
                                    render_step(<<"device_metrics">>, Args, M);
                                #{<<"last_value">> := V} when is_number(V) ->
                                    [to_text(name_of(<<"metric">>, M)), <<": ">>, num(V), <<" now">>];
                                #{<<"no_data_in_window">> := true} ->
                                    [to_text(name_of(<<"metric">>, M)), <<": no samples in the window">>];
                                _ -> to_text(name_of(<<"metric">>, M))
                            end || M <- Ms]);
render_step(<<"device_metrics">>, _Args, #{<<"devices">> := Ds}) ->
    [<<"devices: ">>, lists:join(<<", ">>, [to_text(name_of(<<"device">>, D)) || D <- Ds])];
render_step(<<"device_api">>, Args, R) ->
    Method = string:uppercase(maps:get(<<"method">>, Args, <<"GET">>)),
    [Method, <<" ">>, maps:get(<<"path">>, Args, <<"/">>), <<": ">>, clip(to_text(R), 1500)];
render_step(Tool, _Args, R) ->
    [Tool, <<": ">>, clip(to_text(R), 1500)].

%% The request with its numbers as "#": requests that differ only in their
%% numbers share it.
-spec template(binary()) -> binary().
template(Norm) ->
    re:replace(Norm, <<"\\d+(?:[.,]\\d+)?">>, <<"#">>, [global, {return, binary}]).

%% What the steps do, without their incidental arguments: steps with the
%% same signature are the same procedure.
-spec signature([map()]) -> [{binary(), map()}].
signature(Steps) ->
    lists:usort([{T, maps:without(incidental(T), A)} || #{<<"tool">> := T, <<"args">> := A} <- Steps]).

incidental(<<"device_metrics">>) -> [<<"window_minutes">>, <<"limit">>];
incidental(<<"ask_owner">>) -> [<<"question">>];
incidental(_) -> [].

%% Arguments that take a number of the example, in order of appearance:
%% [#{step, arg, number}] (number: its position among the example's numbers).
-spec slots(binary(), [map()]) -> [map()].
slots(Example, Steps) ->
    Ns = lists:zip(lists:seq(1, length(ordered_numbers(Example))), ordered_numbers(Example)),
    [#{<<"step">> => I, <<"arg">> => K, <<"number">> => J}
     || {I, #{<<"args">> := A}} <- lists:zip(lists:seq(1, length(Steps)), Steps),
        {K, V} <- lists:sort(maps:to_list(A)),
        {J, _} <- lists:sublist([JN || {_, N} = JN <- Ns, same_number(V, N)], 1)].

%% Proc's steps for Message: its slots take Message's numbers. none when
%% the numbers differ where there is no slot.
-spec fill(map(), binary(), binary()) -> {ok, map()} | none.
fill(Proc, Example, Message) ->
    Old = ordered_numbers(Example), New = ordered_numbers(Message),
    Slots = maps:get(<<"slots">>, Proc, []),
    SlotNs = [J || #{<<"number">> := J} <- Slots],
    Fixed = [J || J <- lists:seq(1, length(Old)), not lists:member(J, SlotNs)],
    case length(Old) =:= length(New) andalso
         lists:all(fun(J) -> lists:nth(J, Old) =:= lists:nth(J, New) end, Fixed) andalso Slots =/= [] of
        false -> none;
        true ->
            Steps = maps:get(<<"steps">>, Proc, []),
            Steps1 = lists:foldl(fun(#{<<"step">> := I, <<"arg">> := K, <<"number">> := J}, Acc) ->
                         #{<<"args">> := A} = S = lists:nth(I, Acc),
                         V = to_number(lists:nth(J, New), maps:get(K, A)),
                         lists:sublist(Acc, I - 1) ++ [S#{<<"args">> => A#{K => V}}] ++ lists:nthtail(I, Acc)
                     end, Steps, Slots),
            {ok, Proc#{<<"steps">> => Steps1}}
    end.

ordered_numbers(Text) ->
    case re:run(Text, <<"\\d+(?:[.,]\\d+)?">>, [global, {capture, first, binary}]) of
        {match, Ms} -> [binary:replace(M, <<",">>, <<".">>) || [M] <- Ms];
        nomatch     -> []
    end.

same_number(V, N) when is_integer(V) -> integer_to_binary(V) =:= N;
same_number(V, N) when is_float(V) -> (catch binary_to_float(N)) == V orelse float_to_binary(V, [short]) =:= N;
same_number(V, N) when is_binary(V) -> V =:= N;
same_number(_, _) -> false.

%% The new number in the old argument's type.
to_number(N, Old) when is_integer(Old) ->
    try binary_to_integer(N) catch _:_ -> round(binary_to_float(N)) end;
to_number(N, Old) when is_float(Old) ->
    try binary_to_float(N) catch _:_ -> float(binary_to_integer(N)) end;
to_number(N, _) -> N.

%% -- fleets -------------------------------------------------------------------

%% A sibling (same template) committed Proc: Inst gets a copy as a
%% progenitor, its steps already for Inst (eagent_templates:offer/1), unless
%% it has the same procedure. ok | exists.
-spec adopt(binary(), map(), binary()) -> ok | exists.
adopt(Inst, #{<<"example">> := Example, <<"steps">> := Steps} = Proc, From) ->
    Norm = normalise(Example),
    Same = [P || #{<<"norm">> := N, <<"kind">> := K} = P <- procedure_store:list(Inst),
                 K =:= <<"steps">>, template(N) =:= template(Norm),
                 signature(maps:get(<<"steps">>, P, [])) =:= signature(Steps)],
    case Same of
        [_ | _] -> exists;
        [] ->
            Now = now_ms(),
            ok = procedure_store:put_procedure(#{
                <<"id">> => new_id(), <<"instance">> => Inst, <<"example">> => Example, <<"norm">> => Norm,
                <<"kind">> => <<"steps">>, <<"steps">> => Steps, <<"slots">> => maps:get(<<"slots">>, Proc, []),
                <<"answer">> => null, <<"status">> => <<"progenitor">>,
                <<"reason">> => <<"learned on ", From/binary, " (same template)">>, <<"from_sibling">> => From,
                <<"source_traces">> => [], <<"fast_traces">> => [], <<"model_runs">> => 0, <<"uses">> => 0,
                <<"created_at">> => Now, <<"updated_at">> => Now}),
            ok
    end.

%% -- consolidate --------------------------------------------------------------

%% Merge an instance's procedures that are the same (learn2's rule: answers
%% to the same request, steps of one signature for one template): the most trusted one stays and takes the
%% others' runs and uses. Returns the ids merged away.
-spec consolidate(binary()) -> [binary()].
consolidate(Inst) ->
    Live = [P || P <- procedure_store:list(Inst), maps:get(<<"status">>, P, <<>>) =/= <<"retired">>],
    Groups = maps:groups_from_list(fun(#{<<"norm">> := N, <<"kind">> := <<"answer">>}) -> {answer, N};
                                      (#{<<"norm">> := N, <<"kind">> := K} = P) ->
                                       {template(N), K, signature(maps:get(<<"steps">>, P, []))}
                                   end, Live),
    lists:append([merge(G) || G <- maps:values(Groups), length(G) > 1]).

-spec consolidate_all() -> ok.
consolidate_all() ->
    Insts = lists:usort([I || #{<<"id">> := I} <- catch device_profiles:list_profiles()]),
    Merged = lists:append([consolidate(I) || I <- Insts]),
    Merged =/= [] andalso logger:notice("[fast_path] merged ~b duplicate procedure(s)", [length(Merged)]),
    ok.

merge(Group) ->
    [Keep | Others] = lists:sort(fun(A, B) -> rank(A) >= rank(B) end, Group),
    #{<<"id">> := KeepId} = Keep,
    Sum = fun(K) -> lists:sum([maps:get(K, P, 0) || P <- Group]) end,
    Traces = fun(K) -> lists:foldl(fun(P, Acc) -> lists:foldl(fun add_trace/2, Acc, maps:get(K, P, [])) end,
                                   [], lists:reverse(Group)) end,
    _ = procedure_store:update(KeepId, fun(P) ->
            P#{<<"model_runs">> => Sum(<<"model_runs">>), <<"uses">> => Sum(<<"uses">>),
               <<"source_traces">> => Traces(<<"source_traces">>), <<"fast_traces">> => Traces(<<"fast_traces">>),
               <<"merged">> => maps:get(<<"merged">>, P, 0) + length(Others), <<"updated_at">> => now_ms()}
        end),
    [begin ok = procedure_store:delete(Id), Id end || #{<<"id">> := Id} <- Others].

%% a seed first (seeding again would recreate it), then the most trusted,
%% then the oldest
rank(P) ->
    S = case maps:get(<<"status">>, P, <<>>) of
        <<"mature">> -> 4; <<"committed">> -> 3; <<"awaiting_approval">> -> 2; _ -> 1
    end,
    {maps:is_key(<<"seed_id">>, P), S, -maps:get(<<"created_at">>, P, 0)}.

%% -- seeds --------------------------------------------------------------------

%% Install a template's shipped procedures for an instance. A seed:
%%   seed_id       stable within its template, e.g. <<"ssh.brute_force">>
%%   version       a positive integer; higher replaces lower
%%   example       the request it answers (canonical text)
%%   kind          steps (default, with steps: [#{tool, args}], read-only)
%%                 or answer (with answer)
%%   slots         optional; derived from example and steps when absent
%%   explanations  optional: texts that explain an abnormal result, kept
%%                 with the procedure (for a product that answers without a model)
%%   status        committed (default) or progenitor
%%   source        optional, e.g. <<"template:ssh@1">>
-spec seed(binary(), [map()]) ->
    {ok, #{seeded := [binary()], updated := [binary()], kept := [binary()], skipped := [{binary(), term()}]}}.
seed(Inst, Seeds) when is_binary(Inst), is_list(Seeds) ->
    R = lists:foldl(fun(Spec, Acc) -> seed_one(Inst, Spec, Acc) end,
                    #{seeded => [], updated => [], kept => [], skipped => []}, Seeds),
    _ = consolidate(Inst),
    {ok, maps:map(fun(_, L) -> lists:reverse(L) end, R)}.

%% The procedure id of a seed on an instance: the same every time.
-spec seed_proc_id(binary(), binary()) -> binary().
seed_proc_id(Inst, SeedId) ->
    Hash = binary:encode_hex(crypto:hash(sha256, <<Inst/binary, "/", SeedId/binary>>), lowercase),
    <<"seed_", (binary:part(Hash, 0, 16))/binary>>.

seed_one(Inst, Spec, Acc) ->
    SeedId = case Spec of #{<<"seed_id">> := Sid} when is_binary(Sid) -> Sid; _ -> <<"?">> end,
    case seed_spec(Spec) of
        {error, Why} ->
            add(skipped, {SeedId, Why}, Acc);
        {ok, Seed} ->
            Id = seed_proc_id(Inst, SeedId),
            case procedure_store:get(Id) of
                not_found -> install_seed(Inst, Id, Seed, #{}), add(seeded, Id, Acc);
                {ok, Old} -> upgrade_seed(Inst, Id, Old, Seed, Acc)
            end
    end.

upgrade_seed(Inst, Id, Old, #{<<"seed_version">> := New} = S, Acc) ->
    Owner = maps:get(<<"status_by">>, Old, null) =:= <<"owner">>,
    case {New > maps:get(<<"seed_version">>, Old, 0), maps:get(<<"status">>, Old, <<>>), Owner} of
        {false, _, _} ->
            add(kept, Id, Acc);
        {true, <<"retired">>, true} ->
            add(skipped, {Id, retired_by_owner}, Acc);
        {true, Status, true} ->
            %% a status the owner set survives the upgrade
            install_seed(Inst, Id, S, Old#{<<"keep_status">> => Status}),
            add(updated, Id, Acc);
        {true, _, false} ->
            install_seed(Inst, Id, S, Old),
            add(updated, Id, Acc)
    end.

%% Write the seed (a new version restarts its record: uses and fast runs
%% judge this version), then make it trusted as the owner's policy says.
install_seed(Inst, Id, S, Old) ->
    Now = now_ms(),
    #{<<"seed_id">> := SeedId, <<"seed_version">> := V, <<"example">> := Ex} = S,
    Source = maps:get(<<"source">>, S, <<"seed">>),
    P0 = (maps:without([<<"keep_status">>, <<"merged">>], Old))#{
        <<"id">> => Id, <<"instance">> => Inst, <<"example">> => Ex, <<"norm">> => normalise(Ex),
        <<"kind">> => maps:get(<<"kind">>, S), <<"steps">> => maps:get(<<"steps">>, S, []),
        <<"slots">> => maps:get(<<"slots">>, S), <<"answer">> => maps:get(<<"answer">>, S, null),
        <<"seed_id">> => SeedId, <<"seed_version">> => V, <<"source">> => Source,
        <<"status">> => <<"progenitor">>, <<"reason">> => <<"shipped with ", Source/binary>>,
        <<"source_traces">> => [], <<"fast_traces">> => [], <<"model_runs">> => 0, <<"uses">> => 0,
        <<"created_at">> => maps:get(<<"created_at">>, Old, Now), <<"updated_at">> => Now},
    P1 = case maps:find(<<"explanations">>, S) of
        {ok, E} -> P0#{<<"explanations">> => E};
        error -> maps:remove(<<"explanations">>, P0)
    end,
    ok = procedure_store:put_procedure(P1),
    case {maps:get(<<"keep_status">>, Old, undefined), maps:get(<<"status">>, S)} of
        {undefined, <<"committed">>} -> _ = trust(Id, <<"shipped with ", Source/binary>>);
        {undefined, _} -> ok;
        {Kept, _} -> _ = procedure_store:update(Id, fun(Q) -> Q#{<<"status">> => Kept} end)
    end,
    ok.

seed_spec(#{<<"seed_id">> := SeedId, <<"version">> := V, <<"example">> := Ex} = Spec)
  when is_binary(SeedId), is_integer(V), V >= 1, is_binary(Ex), Ex =/= <<>> ->
    Valid = re:run(SeedId, <<"^[a-z0-9_.:-]{1,128}$">>, [{capture, none}]) =:= match,
    Status = maps:get(<<"status">>, Spec, <<"committed">>),
    Kind = maps:get(<<"kind">>, Spec, <<"steps">>),
    Steps = maps:get(<<"steps">>, Spec, []),
    Expl = maps:get(<<"explanations">>, Spec, #{}),
    if
        not Valid -> {error, invalid_seed_id};
        Status =/= <<"committed">>, Status =/= <<"progenitor">> -> {error, invalid_status};
        not is_map(Expl) -> {error, invalid_explanations};
        Kind =:= <<"answer">> ->
            case maps:get(<<"answer">>, Spec, undefined) of
                A when is_binary(A), A =/= <<>> ->
                    {ok, (base(Spec, Status, Kind))#{<<"answer">> => A, <<"slots">> => []}};
                _ -> {error, answer_missing}
            end;
        Kind =:= <<"steps">> ->
            case seed_steps(Steps) of
                ok ->
                    Slots = case maps:get(<<"slots">>, Spec, undefined) of
                        undefined -> slots(Ex, Steps);
                        L when is_list(L) -> L
                    end,
                    {ok, (base(Spec, Status, Kind))#{<<"steps">> => Steps, <<"slots">> => Slots}};
                {error, _} = E -> E
            end;
        true -> {error, invalid_kind}
    end;
seed_spec(_) ->
    {error, invalid_seed}.

base(Spec, Status, Kind) ->
    (maps:with([<<"seed_id">>, <<"example">>, <<"explanations">>, <<"source">>], Spec))#{
        <<"seed_version">> => maps:get(<<"version">>, Spec), <<"status">> => Status, <<"kind">> => Kind}.

%% Seeds only read: a step that would change the target needs the model and
%% the owner, never a shipped procedure.
seed_steps([]) -> {error, no_steps};
seed_steps(Steps) when is_list(Steps) ->
    Bad = [S || S <- Steps, not (is_map(S) andalso is_binary(maps:get(<<"tool">>, S, undefined))
                                 andalso is_map(maps:get(<<"args">>, S, undefined)) andalso read_only(S))],
    case Bad of
        [] -> ok;
        _ -> {error, {steps_not_read_only, [maps:get(<<"tool">>, S, null) || S <- Bad, is_map(S)]}}
    end;
seed_steps(_) -> {error, invalid_steps}.

add(K, V, Acc) -> maps:update_with(K, fun(L) -> [V | L] end, Acc).

%% -- Internal -----------------------------------------------------------------

eligible(#{<<"status">> := Status}, _P, _Message) when Status =/= <<"committed">>,
                                                       Status =/= <<"mature">> ->
    {no, {procedure_not_trusted, Status}};
eligible(#{<<"example">> := Example} = Proc0, P, Message) ->
    Ttl = application:get_env(agents, fast_path_answer_ttl_days, 30) * 86_400_000,
    Filled = case numbers(Message) =:= numbers(Example) of
        true -> {ok, Proc0};
        false -> fill(Proc0, Example, Message)
    end,
    Extra = mentioned_metrics(Message, P) -- mentioned_metrics(Example, P),
    case {Filled, Proc0} of
        {none, _} ->
            {no, different_numbers};
        _ when Extra =/= [] ->
            {no, {different_metrics, Extra}};
        {{ok, Proc}, _} when Proc =/= Proc0 ->
            case eligible(Proc#{<<"example">> => Message}, P, Message) of
                ok -> {ok, Proc};
                No -> No
            end;
        {_, #{<<"kind">> := <<"answer">>, <<"updated_at">> := At}} ->
            case now_ms() - At > Ttl of
                true  -> {no, stale_answer};
                false -> ok
            end;
        {_, #{<<"kind">> := <<"steps">>, <<"steps">> := Steps}} ->
            case lists:all(fun read_only/1, Steps) orelse
                 maps:get(<<"fast_path_writes">>, P, false) =:= true of
                true  -> ok;
                false -> {no, writes_need_the_model}
            end
    end.

%% The profile's metrics a text mentions: by name ("pt_101", "PT-101"), or by
%% the first part of the name when it is a word of four letters or more that
%% begins a word of the text ("level_pct": "level"; "temp_c": "temperature").
-spec mentioned_metrics(binary(), map()) -> [binary()].
mentioned_metrics(Text, Profile) ->
    Norm = normalise(Text),
    Words = binary:split(Norm, <<" ">>, [global]),
    lists:usort([N || #{<<"name">> := N} <- maps:get(<<"metrics">>, Profile, []), is_binary(N),
                      begin
                          Name = normalise(N),
                          [First | _] = binary:split(Name, <<" ">>) ++ [<<>>],
                          binary:match(Norm, Name) =/= nomatch orelse
                          (string:length(First) >= 4 andalso
                           lists:any(fun(W) -> string:prefix(W, First) =/= nomatch end, Words))
                      end]).

%% Bring the maturity up to date from the outcomes scored so far.
refresh(#{<<"id">> := Id, <<"status">> := Status} = P) ->
    Fast = [outcome(T) || T <- maps:get(<<"fast_traces">>, P, [])],
    Source = [outcome(T) || T <- maps:get(<<"source_traces">>, P, [])],
    case maturity(P, Source, Fast) of
        none -> P;
        {<<"committed">>, Why} when Status =:= <<"progenitor">> ->
            logger:notice("[fast_path] procedure ~s of ~s qualified (~s)", [Id, maps:get(<<"instance">>, P), Why]),
            case trust(Id, Why) of
                {ok, Updated} -> Updated;
                not_found -> P
            end;
        {New, Why} ->
            logger:notice("[fast_path] procedure ~s of ~s: ~s -> ~s (~s)",
                          [Id, maps:get(<<"instance">>, P), Status, New, Why]),
            case procedure_store:update(Id, fun(Q) ->
                     trusted_at(New, Q#{<<"status">> => New, <<"reason">> => Why, <<"updated_at">> => now_ms()})
                 end) of
                {ok, Updated} -> Updated;
                not_found     -> P
            end
    end.

%% A metric value outside the profile's normal range, in any read a replay
%% makes: {true, #{metric, value}} when a current value is out of range,
%% {peak, #{metric, value, now}} when only a value earlier in the window was
%% (a spike that is over), else false. Until 2026-11-27 only a one-metric
%% summary was checked: in production 26 of the trusted procedures' steps
%% list all metrics, and none of them could ever hand over (0 escalations in
%% 7,908 fast answers while alerts were open).
abnormal(Tool, Args, Decoded, P) ->
    Ranges = maps:from_list([{N, R} || #{<<"name">> := N} = R <- maps:get(<<"metrics">>, P, []), is_binary(N),
                                       is_number(maps:get(<<"min">>, R, undefined)) orelse
                                       is_number(maps:get(<<"max">>, R, undefined))]),
    Out = fun(M, V) ->
              case maps:find(M, Ranges) of
                  {ok, R} ->
                      Lo = maps:get(<<"min">>, R, undefined), Hi = maps:get(<<"max">>, R, undefined),
                      is_number(V) andalso ((is_number(Lo) andalso V < Lo) orelse (is_number(Hi) andalso V > Hi));
                  error -> false
              end
          end,
    Obs = observations(Tool, Args, Decoded, maps:keys(Ranges)),
    case [{M, Now} || {M, Now, _} <- Obs, Out(M, Now)] of
        [{M, Now} | _] -> {true, #{metric => M, value => Now}};
        [] ->
            case [{M, V, Now} || {M, Now, W} <- Obs, V <- W, Out(M, V)] of
                [{M, V, Now} | _] -> {peak, #{metric => M, value => V, now => Now}};
                [] -> false
            end
    end.

%% What a read says about the profile's metrics: [{Metric, Now, Window}].
-spec observations(binary(), map(), term(), [binary()]) -> [{binary(), number() | undefined, [number()]}].
observations(<<"device_metrics">>, Args, #{<<"last">> := L} = R, _Names) ->
    [{maps:get(<<"metric">>, R, maps:get(<<"metric">>, Args, undefined)), L,
      [V || V <- [maps:get(<<"min">>, R, undefined), maps:get(<<"max">>, R, undefined)], is_number(V)]}];
observations(<<"device_metrics">>, Args, #{<<"samples">> := [_ | _] = S} = R, _Names) ->
    Vs = [V || #{<<"value">> := V} <- S, is_number(V)],
    [{maps:get(<<"metric">>, R, maps:get(<<"metric">>, Args, undefined)), lists:last(Vs), Vs} || Vs =/= []];
observations(<<"device_metrics">>, _Args, #{<<"metrics">> := Ms}, _Names) when is_list(Ms) ->
    [{M, V, []} || #{<<"metric">> := M} = X <- Ms, V <- [maps:get(<<"last_value">>, X, maps:get(<<"last">>, X, undefined))],
                   is_number(V)];
observations(<<"device_metrics">>, _Args, _R, _Names) ->
    [];
observations(_Tool, _Args, R, Names) ->
    %% any other read (device_api, an MCP tool): numbers under a metric's name
    [{M, V, []} || {M, V} <- named_numbers(R, Names)].

named_numbers(M, Names) when is_map(M) ->
    lists:append([case lists:member(K, Names) andalso is_number(V) of
                      true -> [{K, V}];
                      false -> named_numbers(V, Names)
                  end || {K, V} <- maps:to_list(M)]);
named_numbers(L, Names) when is_list(L) ->
    lists:append([named_numbers(X, Names) || X <- L]);
named_numbers(_, _) ->
    [].



%% The first time a procedure becomes trusted: when, and after how many
%% model runs (learning speed, eagent_stats).
trusted_at(<<"committed">>, #{<<"committed_at">> := _} = P) -> P;
trusted_at(<<"committed">>, P) ->
    P#{<<"committed_at">> => now_ms(), <<"model_runs_to_commit">> => maps:get(<<"model_runs">>, P, 1)};
trusted_at(_Status, P) -> P.

read_only(#{<<"tool">> := <<"device_api">>, <<"args">> := A}) ->
    string:uppercase(maps:get(<<"method">>, A, <<"GET">>)) =:= <<"GET">>;
read_only(#{<<"tool">> := T}) ->
    %% an extension's tool that says it only reads (eagent_ext) counts as the built-in ones
    lists:member(T, ?READ_TOOLS) orelse lists:member(T, eagent_ext:read_only_tools()) orelse mcp_read_only(T).

%% An MCP tool marked read-only (tools_mcp): learned and replayed like a read.
mcp_read_only(T) ->
    erlang:function_exported(tools_mcp, read_only, 1) andalso tools_mcp:read_only(T).

ok_result({ok, _}) -> true;
ok_result(_)       -> false.

answer_of(<<"answer">>, Reply) -> Reply;
answer_of(_Steps, _Reply)      -> <<>>.

add_trace(undefined, Ts) -> Ts;
add_trace(T, Ts) -> lists:sublist([T | lists:delete(T, Ts)], ?MAX_TRACES).

dedup(L) -> dedup(L, []).
dedup([], Acc) -> lists:reverse(Acc);
dedup([H | T], Acc) ->
    case lists:member(H, Acc) of
        true  -> dedup(T, Acc);
        false -> dedup(T, [H | Acc])
    end.

name_of(K, M) when is_map(M) -> maps:get(K, M, M);
name_of(_K, V) -> V.

decode(B) when is_binary(B) ->
    try jsx:decode(B, [return_maps]) catch _:_ -> B end;
decode(Other) -> Other.

num(N) when is_integer(N) -> integer_to_binary(N);
num(N) when is_float(N)   -> float_to_binary(N, [{decimals, 4}, compact]);
num(Other)                -> to_text(Other).

time(Ms) when is_integer(Ms) ->
    {{_, _, _}, {H, M, S}} = calendar:system_time_to_local_time(Ms, millisecond),
    iolist_to_binary(io_lib:format("~2..0B:~2..0B:~2..0B", [H, M, S]));
time(_) -> <<"?">>.

to_text(B) when is_binary(B) -> B;
to_text(T) ->
    try jsx:encode(T) catch _:_ -> iolist_to_binary(io_lib:format("~0p", [T])) end.

clip(B, Max) ->
    case string:length(B) =< Max of
        true  -> B;
        false -> <<(unicode:characters_to_binary(string:slice(B, 0, Max)))/binary, "…"/utf8>>
    end.

new_id() ->
    <<"proc_", (binary:encode_hex(crypto:strong_rand_bytes(8), lowercase))/binary>>.

now_ms() -> erlang:system_time(millisecond).
