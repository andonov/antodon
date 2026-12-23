%% device_profiles_handler.erl
%%
%% GET    /api/profiles               → profiles with their agent ids
%% GET    /api/profiles/:id           → profile + readiness (docs indexed?
%%                                      metrics reporting? agent running?)
%% PUT    /api/profiles/:id           → create/replace (JSON body; "id" optional,
%%                                      must match the path if given)
%% DELETE /api/profiles/:id           → delete profile and its procedures, stop its agent
%% POST   /api/profiles/:id/agent     → start its agent (or return the running
%%                                      one); ?restart=true rebuilds it. Saving
%%                                      a profile stops its agent and its
%%                                      related owners' (their prompts name it)
%% GET    /api/profiles/:id/prompt    → the system prompt the agent gets
%% POST   /api/profiles/:id/chat      {"message": "...", "mode"?: "auto" | "deep",
%%                                       "requester"?: "...", "conversation_id"?: "..."}
%%                                      Each requester (and conversation) has its own
%%                                      history with the instance's model.
%%                                      → {"reply", "path", "procedure", "escalated",
%%                                         "learned", "phase_trace", "duration_ms",
%%                                         "learning"}
%%                                      Runs the 8-phase pipeline (eagent_pipeline):
%%                                      a routine request is answered by a learned
%%                                      procedure without the model ("path": "fast"),
%%                                      anything else by the agent ("deep"), which
%%                                      may teach a new procedure. With agentlearn
%%                                      in the node (run.sh) runs are
%%                                      traced and metrics-scored ("learning": true)
%%                                      and procedures mature from those scores;
%%                                      otherwise they need approving (below).
%% POST   /api/profiles/:id/jobs      the chat's body → 202 {"job_id", "status": "running", "poll"}:
%%                                      the same request run in the background (eagent_jobs),
%%                                      for work that takes minutes; at most 4 running per
%%                                      instance (429). A job is its starter's only.
%% GET    /api/profiles/:id/jobs      → {"jobs": [...]}: yours, newest first, without results
%% GET    /api/profiles/:id/jobs/:job → {"id", "status": "running" | "done" | "failed",
%%                                      "result"? (as chat returns), "error"?}; 404 once
%%                                      gone (24 h after it finished, or a restart)
%% POST   /api/profiles/:id/feedback  {"run_id"?: "...", "procedure"?: "...",
%%                                       "helpful": true | false, "correct_answer"?: "..."}
%%                                      A person's verdict on a chat's answer. With
%%                                      learn: on the run (run_id from the chat),
%%                                      final for that run; its procedure matures or
%%                                      retires from it. Without: on the procedure
%%                                      (the chat's "procedure", or the one it
%%                                      "learned"): helpful approves a progenitor,
%%                                      not helpful retires it. A run found helpful
%%                                      is suggested as a golden case; one not
%%                                      helpful with a correct_answer becomes one.
%% GET    /api/profiles/:id/rules                 → the rules learned for the instance
%% PUT    /api/profiles/:id/rules/:rule           {"status": "active" | "deprecated"}: approve or retire
%% GET    /api/profiles/:id/procedures            → the instance's procedures
%% PUT    /api/profiles/:id/procedures/:proc      {"status": "committed" | "retired"
%%                                                  | "progenitor"} → approve, retire,
%%                                                  reset
%% DELETE /api/profiles/:id/procedures/:proc      → forget it
%%
%% /api/agents/:agent_id/chat also works, but never learns.
-module(device_profiles_handler).
-export([init/2, client_check/2]).

-ifdef(TEST).
-export([public_error/2]).
-endif.

-define(MAX_BODY, 256 * 1024).

init(Req0, State) ->
    Id = cowboy_req:binding(id, Req0),
    Action = cowboy_req:binding(action, Req0),
    Req = case cowboy_req:binding(sub, Req0) of
        undefined -> handle(cowboy_req:method(Req0), Id, Action, Req0);
        Sub       -> handle_sub(cowboy_req:method(Req0), Id, Action, Sub, Req0)
    end,
    {ok, Req, State}.

handle(<<"GET">>, undefined, undefined, Req) ->
    %% the cluster's other nodes' instances too, each with its node
    All = case eagent_cluster:enabled() of
        true -> [P#{<<"node">> => atom_to_binary(node())} || P <- device_profiles:list_profiles()]
                ++ eagent_cluster:peer_profiles();
        false -> device_profiles:list_profiles()
    end,
    %% a client token sees only its own instances
    Mine = case nova_auth:client(Req) of
        undefined -> All;
        #{prefix := Pre} -> [P || #{<<"id">> := I} = P <- All, prefixed(I, Pre)]
    end,
    reply(200, #{profiles => Mine}, Req);

handle(<<"GET">>, Id, undefined, Req) ->
    case device_profiles:overview(Id) of
        {ok, O}           -> reply(200, O, Req);
        {error, not_found} -> not_found(Id, Req)
    end;

handle(<<"GET">>, Id, <<"prompt">>, Req) ->
    case device_profiles:get_profile(Id) of
        {ok, _}            -> reply(200, #{id => Id, system_prompt => device_profiles:prompt(Id)}, Req);
        {error, not_found} -> not_found(Id, Req)
    end;

handle(<<"PUT">>, Id, undefined, Req0) ->
    case cowboy_req:read_body(Req0, #{length => ?MAX_BODY}) of
        {more, _, Req1} ->
            reply(413, #{error => <<"profile too large">>}, Req1);
        {ok, Body, Req1} ->
            case catch jsx:decode(Body, [return_maps]) of
                #{<<"id">> := Other} when Other =/= Id ->
                    reply(400, #{error => <<"id in body does not match the URL">>}, Req1);
                Map0 when is_map(Map0) ->
                    Client = nova_auth:client(Req1),
                    %% a client's API base URL it may not call yet: the rest is
                    %% saved, the URL waits for the operator (eagent_client_urls)
                    {Map1, Proposed} = proposed_url(Client, Map0),
                    Map = operator_fields(Client, Id, Map1),
                    case client_profile_check(Client, Map) of
                        {error, Field, Why} ->
                            reply(403, #{error => <<"not allowed for this client">>, field => Field,
                                         reason => Why}, Req1);
                        ok ->
                            case device_profiles:put_profile(Map#{<<"id">> => Id}) of
                                {ok, P} when Proposed =/= undefined ->
                                    _ = catch eagent_golden:run(Id, <<"profile_change">>),
                                    Url = case eagent_client_urls:propose(maps:get(name, Client), Id, Proposed) of
                                        {ok, #{id := AId}} -> #{status => <<"waiting for the operator">>,
                                                                url => Proposed, approval => AId};
                                        Other -> #{status => <<"not proposed">>, url => Proposed, reason => fmt(Other)}
                                    end,
                                    reply(202, #{profile => P, api_base_url => Url}, Req1);
                                {ok, P} ->
                                    %% its agent (and its related owners') was stopped: the
                                    %% next request starts it with this profile; its golden
                                    %% set checks the change (when it has one)
                                    _ = catch eagent_golden:run(Id, <<"profile_change">>),
                                    reply(200, #{profile => P}, Req1);
                                {error, {invalid, Field, Why}} ->
                                    reply(400, #{error => <<"invalid profile">>, field => Field, reason => Why}, Req1);
                                {error, Reason} ->
                                    reply(500, #{error => fmt(Reason)}, Req1)
                            end
                    end;
                _ ->
                    reply(400, #{error => <<"invalid json">>}, Req1)
            end
    end;

handle(<<"DELETE">>, Id, undefined, Req) ->
    %% with its procedures and metrics; its alerts resolve, approvals cancel
    case device_profiles:delete_instance(Id) of
        {ok, #{procedures := NP, samples := NS}} ->
            reply(200, #{status => <<"deleted">>, id => Id, procedures_deleted => NP,
                         metric_samples_deleted => NS}, Req);
        {error, not_found} -> not_found(Id, Req)
    end;

handle(<<"POST">>, Id, <<"chat">>, Req0) ->
    case chat_request(Req0) of
        {ok, Msg, Opts, Req1} -> chat_reply(Id, profile_chat(Id, Msg, Opts), Req1);
        {error, Req1} -> Req1
    end;

%% The same request as a job: 202 at once, then GET .../jobs/:job until done.
handle(<<"POST">>, Id, <<"jobs">>, Req0) ->
    case device_profiles:get_profile(Id) of
        {error, not_found} -> not_found(Id, Req0);
        _ ->
            case chat_request(Req0) of
                {ok, Msg, Opts, Req1} ->
                    Meta = #{requester => maps:get(requester, Opts, null)},
                    case eagent_jobs:start(Id, job_owner(Req1), fun() -> profile_chat(Id, Msg, Opts) end, Meta) of
                        {ok, Job} ->
                            reply(202, #{job_id => Job, status => <<"running">>,
                                         poll => <<"/api/v1/instances/", Id/binary, "/jobs/", Job/binary>>}, Req1);
                        {error, busy} ->
                            reply(429, #{error => <<"too many jobs running for this instance">>}, Req1)
                    end;
                {error, Req1} -> Req1
            end
    end;
handle(<<"GET">>, Id, <<"jobs">>, Req) ->
    reply(200, #{jobs => [job_view(Id, J) || J <- eagent_jobs:list(Id, job_owner(Req))]}, Req);

handle(<<"POST">>, Id, <<"agent">>, Req) ->
    Restart = proplists:get_value(<<"restart">>, cowboy_req:parse_qs(Req)) =:= <<"true">>,
    case device_profiles:start_agent(Id, #{restart => Restart}) of
        {ok, #{agent_id := AgentId, started := Started}} ->
            reply(200, #{agent_id => AgentId, started => Started,
                         chat => <<"/api/agents/", AgentId/binary, "/chat">>}, Req);
        {error, not_found} -> not_found(Id, Req);
        {error, Reason}    -> reply(500, #{error => fmt(Reason)}, Req)
    end;

handle(<<"POST">>, Id, <<"feedback">>, Req0) ->
    case cowboy_req:read_body(Req0, #{length => ?MAX_BODY}) of
        {more, _, Req1} ->
            reply(413, #{error => <<"body too large">>}, Req1);
        {ok, Body, Req1} ->
            case catch jsx:decode(Body, [return_maps]) of
                #{<<"helpful">> := Helpful} = In when is_boolean(Helpful) ->
                    case feedback(Id, In, Helpful) of
                        {ok, Result}       -> reply(200, correction(Id, In, Result), Req1);
                        {error, not_found} -> reply(404, #{error => <<"unknown run or procedure">>}, Req1);
                        {error, Why}       -> reply(400, #{error => fmt(Why)}, Req1)
                    end;
                _ ->
                    reply(400, #{error => <<"expected {\"helpful\": true | false, \"run_id\" or \"procedure\"}">>}, Req1)
            end
    end;

%% the golden set: GET cases and the last run, POST a case
handle(Method, Id, <<"golden">>, Req0) when Method =:= <<"GET">>; Method =:= <<"POST">> ->
    case device_profiles:get_profile(Id) of
        {error, not_found} -> not_found(Id, Req0);
        {ok, _} when Method =:= <<"GET">> ->
            Cases = eagent_golden:cases(Id),
            reply(200, #{id => Id, cases => Cases, last_run => eagent_golden:last_run(Id),
                         %% from helpful answers, until the owner saves (PUT) or deletes them
                         suggested => eagent_golden:suggestions(Id),
                         %% learned rules are measured only with this many cases
                         minimum => eagent_golden:min_cases(),
                         enough => length(Cases) >= eagent_golden:min_cases()}, Req0);
        {ok, _} ->
            with_json(Req0, fun(C, Req1) -> golden_put(Id, maps:remove(<<"id">>, C), Req1) end)
    end;

%% what happened to the instance (eagent_events), newest first:
%% ?since=&until= (ms), ?types=alert.opened,alert.resolved, ?limit= (200)
%% The questions it asked itself for later (follow_up), soonest first.
handle(<<"GET">>, Id, <<"followups">>, Req) ->
    case device_profiles:get_profile(Id) of
        {error, not_found} -> not_found(Id, Req);
        {ok, _} ->
            L = lists:sort(fun(#{due := A}, #{due := B}) -> A =< B end,
                           try eagent_followups:pending(Id) catch _:_ -> [] end),
            reply(200, #{id => Id, followups => L}, Req)
    end;

%% STEM's view of the instance's pipeline: the current or last request's
%% phases with their times and results, the last requests, and totals
%% (stem_status_tracker, kept from the pipeline's phase events).
handle(<<"GET">>, Id, <<"pipeline">>, Req) ->
    case device_profiles:get_profile(Id) of
        {error, not_found} -> not_found(Id, Req);
        {ok, _} ->
            Agent = <<"profile-", Id/binary>>,
            {Status, History} = case whereis(stem_status_tracker) of
                undefined -> {null, []};
                _ -> {case stem_status_tracker:get_status(Agent) of {ok, S} -> S; _ -> null end,
                      stem_status_tracker:get_history(Agent, 10)}
            end,
            reply(200, #{id => Id, status => Status, history => History}, Req)
    end;

handle(<<"GET">>, Id, <<"timeline">>, Req) ->
    case device_profiles:get_profile(Id) of
        {error, not_found} -> not_found(Id, Req);
        {ok, _} ->
            Qs = maps:from_list(cowboy_req:parse_qs(Req)),
            Int = fun(K, D) -> try binary_to_integer(maps:get(K, Qs)) catch _:_ -> D end end,
            Opts0 = #{since => Int(<<"since">>, 0), limit => Int(<<"limit">>, 200)},
            Opts1 = case maps:get(<<"until">>, Qs, undefined) of undefined -> Opts0; _ -> Opts0#{until => Int(<<"until">>, 0)} end,
            Opts = case maps:get(<<"types">>, Qs, undefined) of
                T when is_binary(T), T =/= <<>> -> Opts1#{types => binary:split(T, <<",">>, [global, trim_all])};
                _ -> Opts1
            end,
            reply(200, #{id => Id, events => eagent_events:timeline(Id, Opts)}, Req)
    end;

handle(<<"GET">>, Id, <<"rules">>, Req) ->
    case {device_profiles:get_profile(Id), eagent_chat:learning()} of
        {{error, not_found}, _} -> not_found(Id, Req);
        {{ok, _}, false} -> reply(503, #{error => <<"learn is not running in this node">>}, Req);
        {{ok, _}, true} -> reply(200, #{id => Id, rules => learn_profile_runner:rules_of(Id)}, Req)
    end;

handle(<<"GET">>, Id, <<"procedures">>, Req) ->
    case device_profiles:get_profile(Id) of
        {ok, _}            -> reply(200, #{id => Id, procedures => procedure_store:list(Id)}, Req);
        {error, not_found} -> not_found(Id, Req)
    end;

handle(_, _, _, Req) ->
    reply(405, #{error => <<"method not allowed">>}, Req).

handle_sub(<<"PUT">>, Id, <<"rules">>, RuleId, Req0) ->
    case eagent_chat:learning() of
        false -> reply(503, #{error => <<"learn is not running in this node">>}, Req0);
        true ->
            with_json(Req0, fun(#{<<"status">> := Status}, Req1) when is_binary(Status) ->
                                    case learn_profile_runner:set_rule_status(Id, RuleId, Status) of
                                        {ok, R} -> reply(200, #{rule => R}, Req1);
                                        not_found -> reply(404, #{error => <<"unknown rule">>, id => Id, rule => RuleId}, Req1);
                                        {error, {invalid, F, Why}} -> reply(400, #{error => Why, field => F}, Req1)
                                    end;
                               (_, Req1) -> reply(400, #{error => <<"expected {\"status\": \"active\" | \"deprecated\"}">>}, Req1)
                            end)
    end;
handle_sub(Method, Id, <<"procedures">>, ProcId, Req0) ->
    case procedure_store:get(ProcId) of
        {ok, #{<<"instance">> := Id}} -> procedure(Method, ProcId, Req0);
        _ -> reply(404, #{error => <<"unknown procedure">>, id => Id, procedure => ProcId}, Req0)
    end;
handle_sub(<<"POST">>, Id, <<"golden">>, <<"run">>, Req) ->
    case device_profiles:get_profile(Id) of
        {error, not_found} -> not_found(Id, Req);
        {ok, _} ->
            case eagent_golden:run(Id, <<"manual">>) of
                {ok, Run} -> reply(202, #{run => Run}, Req);
                {error, already_running} -> reply(409, #{error => <<"a run is in progress">>}, Req);
                {error, no_cases} -> reply(400, #{error => <<"no golden cases yet">>}, Req)
            end
    end;
handle_sub(<<"PUT">>, Id, <<"golden">>, CaseId, Req0) when CaseId =/= <<"run">> ->
    case device_profiles:get_profile(Id) of
        {error, not_found} -> not_found(Id, Req0);
        {ok, _} -> with_json(Req0, fun(C, Req1) -> golden_put(Id, C#{<<"id">> => CaseId}, Req1) end)
    end;
handle_sub(<<"DELETE">>, Id, <<"golden">>, CaseId, Req) ->
    case eagent_golden:delete_case(Id, CaseId) of
        ok -> reply(200, #{status => <<"deleted">>, 'case' => CaseId}, Req);
        not_found -> reply(404, #{error => <<"unknown case">>}, Req)
    end;
handle_sub(<<"GET">>, Id, <<"jobs">>, JobId, Req) ->
    case eagent_jobs:get(Id, job_owner(Req), JobId) of
        {ok, J} -> reply(200, job_view(Id, J), Req);
        {error, not_found} -> reply(404, #{error => <<"no such job (jobs are kept 24 hours, and not across a restart)">>}, Req)
    end;
handle_sub(_, _, _, _, Req) ->
    reply(404, #{error => <<"not found">>}, Req).

golden_put(Id, C, Req) ->
    case eagent_golden:put_case(Id, C) of
        {ok, Case} -> reply(200, #{'case' => Case}, Req);
        {error, {invalid, F, Why}} -> reply(400, #{error => <<"invalid case">>, field => F, reason => Why}, Req);
        {error, {too_many_cases, N}} -> reply(409, #{error => <<"too many cases">>, max => N}, Req)
    end.

%% The JSON object of the body, or 400/413.
with_json(Req0, F) ->
    case cowboy_req:read_body(Req0, #{length => ?MAX_BODY}) of
        {more, _, Req1} -> reply(413, #{error => <<"body too large">>}, Req1);
        {ok, Body, Req1} ->
            case catch jsx:decode(Body, [return_maps]) of
                M when is_map(M) -> F(M, Req1);
                _ -> reply(400, #{error => <<"invalid json">>}, Req1)
            end
    end.

%% "Not helpful, the right answer is ...": the run's question joins the
%% golden set, judged against the correction.
correction(Id, #{<<"helpful">> := false, <<"run_id">> := RunId, <<"correct_answer">> := A}, Result)
  when is_binary(RunId), is_binary(A), A =/= <<>> ->
    case eagent_golden:from_feedback(Id, RunId, A) of
        {ok, #{<<"id">> := CaseId}} -> Result#{golden_case => CaseId};
        {error, Why} -> Result#{golden_case => null, golden_error => fmt(Why)}
    end;
%% "Helpful": the run's question and answer are suggested as a case.
correction(Id, #{<<"helpful">> := true, <<"run_id">> := RunId}, Result) when is_binary(RunId) ->
    case eagent_golden:suggest_from_helpful(Id, RunId) of
        {ok, #{<<"id">> := CaseId}} -> Result#{suggested_case => CaseId};
        {error, Why} -> Result#{suggested_case => null, suggestion_skipped => fmt(Why)}
    end;
correction(_Id, _In, Result) ->
    Result.

procedure(<<"PUT">>, ProcId, Req0) ->
    case cowboy_req:read_body(Req0, #{length => ?MAX_BODY}) of
        {ok, Body, Req1} ->
            case catch jsx:decode(Body, [return_maps]) of
                #{<<"status">> := Status} ->
                    case fast_path:set_status(ProcId, Status) of
                        {ok, P} -> reply(200, #{procedure => P}, Req1);
                        {error, {invalid, F, Why}} -> reply(400, #{error => Why, field => F}, Req1);
                        not_found -> reply(404, #{error => <<"unknown procedure">>}, Req1)
                    end;
                _ -> reply(400, #{error => <<"expected {\"status\": \"...\"}">>}, Req1)
            end;
        {more, _, Req1} ->
            reply(413, #{error => <<"body too large">>}, Req1)
    end;
procedure(<<"DELETE">>, ProcId, Req) ->
    ok = procedure_store:delete(ProcId),
    reply(200, #{status => <<"deleted">>, procedure => ProcId}, Req);
procedure(_, _, Req) ->
    reply(405, #{error => <<"method not allowed">>}, Req).

%% On the run when agentlearn records runs; else on the procedure.
correction_triples(_Id, _RunId, <<>>) -> ok;
correction_triples(Id, RunId, Note) ->
    case catch device_profiles:get_profile(Id) of
        {ok, #{<<"knowledge_graph">> := true, <<"docs_domain">> := D}} ->
            catch eagent_triples:extract(D, <<"correction:", RunId/binary>>, Note);
        _ -> ok
    end.

feedback(Id, In, Helpful) ->
    RunId = maps:get(<<"run_id">>, In, null),
    ProcId = maps:get(<<"procedure">>, In, null),
    Learning = eagent_chat:learning(),
    if
        Learning andalso is_binary(RunId) ->
            Note = case maps:get(<<"correct_answer">>, In, <<>>) of N when is_binary(N) -> N; _ -> <<>> end,
            %% a person's correct answer: its facts as triples too, where the instance keeps them
            _ = correction_triples(Id, RunId, Note),
            case learn_profile_runner:feedback(Id, RunId, Helpful, Note) of
                {ok, Outcome} -> {ok, #{run_id => RunId, outcome => Outcome}};
                {error, R} when R =:= unknown_run; R =:= not_this_instance -> {error, not_found};
                {error, _} = E -> E
            end;
        is_binary(ProcId) ->
            case procedure_store:get(ProcId) of
                {ok, #{<<"instance">> := Id, <<"status">> := Status}} ->
                    New = case {Helpful, Status} of
                        {true, <<"progenitor">>} -> <<"committed">>;
                        {true, S}                -> S;
                        {false, _}               -> <<"retired">>
                    end,
                    {ok, P} = case {New =:= Status, New} of
                        {true, _}               -> {ok, #{<<"status">> => Status}};
                        %% helpful: trusted, or waiting for the owner if they approve procedures
                        {false, <<"committed">>} -> fast_path:trust(ProcId, <<"a person found it helpful">>);
                        {false, _}              -> fast_path:set_status(ProcId, New)
                    end,
                    {ok, #{procedure => ProcId, status => maps:get(<<"status">>, P)}};
                _ -> {error, not_found}
            end;
        true ->
            {error, <<"give the chat's run_id (with learn running) or a procedure">>}
    end.

%% The 8-phase pipeline, the same way the monitor runs it (eagent_chat).
%% A chat request's message and options, or the reply already sent.
chat_request(Req0) ->
    case cowboy_req:read_body(Req0, #{length => ?MAX_BODY}) of
        {more, _, Req1} ->
            {error, reply(413, #{error => <<"message too large">>}, Req1)};
        {ok, Body, Req1} ->
            case catch jsx:decode(Body, [return_maps]) of
                #{<<"message">> := Msg} = In when is_binary(Msg), Msg =/= <<>> ->
                    Opts0 = case maps:get(<<"mode">>, In, <<"auto">>) of
                        <<"deep">> -> #{mode => deep};
                        _          -> #{mode => auto}
                    end,
                    %% a client token's requests are attributed to the client
                    Opts1 = case {maps:get(<<"requester">>, In, undefined), nova_auth:client(Req1)} of
                        {R, undefined} when is_binary(R) -> Opts0#{requester => R};
                        {R, #{name := C}} when is_binary(R) -> Opts0#{requester => <<C/binary, ":", R/binary>>};
                        {_, #{name := C}} -> Opts0#{requester => C};
                        _ -> Opts0
                    end,
                    %% separate conversations of one requester (eagent_chat:thread/1)
                    Opts = case maps:get(<<"conversation_id">>, In, null) of
                        Conv when is_binary(Conv), byte_size(Conv) > 0, byte_size(Conv) =< 128 -> Opts1#{conversation => Conv};
                        _ -> Opts1
                    end,
                    Opts2a = case nova_auth:client(Req1) of
                        #{name := Team} -> Opts#{client => Team};   %% its model-call quota
                        _ -> Opts
                    end,
                    %% this request's work settings, over the profile's: work in
                    %% stages (a survey, an outline, each part) needs a schema per stage
                    Opts2 = case work_opts(In) of
                        {ok, W} when map_size(W) > 0 -> Opts2a#{work => W};
                        {ok, _} -> Opts2a;
                        {error, _} -> Opts2a
                    end,
                    %% a task's tools start a process on this node: the operator only
                    TaskByClient = maps:is_key(task_tools, maps:get(work, Opts2, #{}))
                                       andalso nova_auth:client(Req1) =/= undefined,
                    case TaskByClient of
                        true -> {error, reply(403, #{error => <<"task_tools: the operator's token only">>}, Req1)};
                        false -> {ok, Msg, Opts2, Req1}
                    end;
                _ ->
                    {error, reply(400, #{error => <<"expected {\"message\": \"...\"}">>}, Req1)}
            end
    end.

chat_reply(Id, Got, Req1) ->
    case Got of
        {ok, Result}       -> reply(200, Result, Req1);
        {error, not_found} -> not_found(Id, Req1);
        {error, {quota_exceeded, model_calls, Retry, Limit}} ->
            cowboy_req:reply(429, #{<<"content-type">> => <<"application/json">>,
                                    <<"retry-after">> => integer_to_binary(Retry)},
                             jsx:encode(#{error => <<"model-call quota used up">>,
                                          limit => model_calls, per_hour => Limit,
                                          retry_after_s => Retry}), Req1);
        {error, Reason}    -> reply(502, #{error => public_error(Id, Reason),
                                           error_type => <<"model_call_failed">>}, Req1)
    end.

%% Who a job belongs to: the client token's name, else the operator.
job_owner(Req) ->
    case nova_auth:client(Req) of
        #{name := C} -> C;
        _ -> <<"operator">>
    end.

job_view(Id, J) ->
    Base = maps:with([id, status, started_at, finished_at, requester], J),
    case J of
        #{status := done, result := R} -> Base#{result => R};
        #{status := failed, error := {quota_exceeded, model_calls, Retry, _}} ->
            Base#{error => <<"model-call quota used up">>, retry_after_s => Retry};
        #{status := failed, error := not_found} -> Base#{error => <<"no such instance">>};
        #{status := failed, error := E} -> Base#{error => public_error(Id, E)};
        _ -> Base
    end.

profile_chat(Id, Msg, Opts) ->
    eagent_chat:chat(Id, Msg, Opts).

%% What a failed chat tells the caller: the reason without the internal
%% calls around it, which carry request options such as the model
%% endpoint's API key. The full (redacted) reason is logged.
public_error(Id, Reason) ->
    Clean = redact(Reason),
    logger:warning("[profiles] chat with ~s failed: ~0p", [Id, Clean]),
    fmt(innermost(Clean)).

%% {agent_failed, {{Why, Stack}, {gen_server, call, Args}}} and the like:
%% keep the tag and the innermost reason.
innermost({Tag, {{Why, Stack}, {gen_server, call, _}}}) when is_atom(Tag), is_list(Stack) ->
    {Tag, innermost(Why)};
innermost({{Why, Stack}, {gen_server, call, _}}) when is_list(Stack) ->
    innermost(Why);
innermost({Tag, Why}) when is_atom(Tag) ->
    {Tag, innermost(Why)};
innermost(Why) ->
    Why.

redact(M) when is_map(M) ->
    maps:map(fun(K, V) ->
                 case secret_key(K) of
                     true  -> <<"[redacted]">>;
                     false -> redact(V)
                 end
             end, M);
redact(L) when is_list(L) -> [redact(E) || E <- L];
redact(T) when is_tuple(T) -> list_to_tuple(redact(tuple_to_list(T)));
redact(<<"fvl_", _/binary>>) -> <<"[redacted]">>;
redact(Other) -> Other.

secret_key(K) when is_atom(K) -> secret_key(atom_to_binary(K));
secret_key(K) when is_binary(K) ->
    lists:member(string:lowercase(K), [<<"api_key">>, <<"apikey">>, <<"authorization">>,
                                       <<"token">>, <<"x-api-key">>, <<"anthropic_key">>]);
secret_key(_) -> false.

not_found(Id, Req) ->
    reply(404, #{error => <<"unknown profile">>, id => Id}, Req).

%% A client token (nova_auth) configures only its own instances, with tools
%% that cannot reach beyond them: no MCP servers, no generic HTTP; an API
%% base URL only under the prefixes it may call (eagent_client_urls: the
%% operator's AGENTS_CLIENT_API_URLS, or approved proposals).
-define(CLIENT_TOOLS, [<<"knowledge_base_retrieval">>, <<"device_metrics">>, <<"device_api">>,
                       <<"ask_owner">>]).

%% A client's limits on a profile (also for instances from a template):
%% its own ids only, the tools and URLs it may use.
-spec client_check(map() | undefined, map()) -> ok | {error, binary(), binary()}.
client_check(undefined, _) -> ok;
client_check(#{name := Name, prefix := Pre} = C, #{<<"id">> := Id} = P) ->
    case prefixed(Id, Pre) of
        false -> {error, <<"id">>, <<"an id starting with ", Pre/binary>>};
        true ->
            case [K || K <- eagent_ext:operator_sections(), maps:is_key(K, P)] of
                [K | _] -> {error, K, <<"set up by the operator">>};
                [] -> client_check1(C, Name, P)
            end
    end.

client_check1(C, Name, P) ->
    case maps:get(<<"api_base_url">>, P, undefined) of
        U when is_binary(U) ->
            case eagent_client_urls:allowed(Name, U) of
                true -> client_profile_check(C, P);
                false -> {error, <<"api_base_url">>, <<"a URL your team may call (propose it with a profile PUT)">>}
            end;
        _ -> client_profile_check(C, P)
    end.

%% {Map without api_base_url, Url} when a client sets one it may not call
%% yet; {Map, undefined} otherwise.
proposed_url(#{name := Name}, #{<<"api_base_url">> := U} = Map) when is_binary(U) ->
    case eagent_client_urls:allowed(Name, U) of
        true -> {Map, undefined};
        false -> {maps:remove(<<"api_base_url">>, Map), U}
    end;
proposed_url(_, Map) ->
    {Map, undefined}.

%% What only the operator sets (eagent_ext's operator_sections): a client's save keeps
%% the stored value, whatever it sends.
operator_fields(undefined, _Id, Map) -> Map;
operator_fields(_Client, Id, Map) ->
    Stored = case catch device_profiles:get_profile(Id) of {ok, P} -> P; _ -> #{} end,
    lists:foldl(fun(K, M) ->
                    case maps:find(K, Stored) of
                        {ok, V} -> M#{K => V};
                        error -> maps:remove(K, M)
                    end
                end, Map, eagent_ext:operator_sections()).

prefixed(Id, Pre) ->
    byte_size(Id) > byte_size(Pre) andalso binary:part(Id, 0, byte_size(Pre)) =:= Pre.

client_profile_check(undefined, _) -> ok;
client_profile_check(#{prefix := Pre}, Map) ->
    Mine = fun(X) -> is_binary(X) andalso byte_size(X) > byte_size(Pre)
                     andalso binary:part(X, 0, byte_size(Pre)) =:= Pre end,
    Ids = fun(K) -> case maps:get(K, Map, []) of L when is_list(L) -> L; _ -> [] end end,
    Checks = [
        {<<"depends_on">>, lists:all(Mine, Ids(<<"depends_on">>)), <<"only instances starting with ", Pre/binary>>},
        {<<"consults">>, lists:all(Mine, Ids(<<"consults">>)), <<"only instances starting with ", Pre/binary>>},
        {<<"docs_domain">>, not maps:is_key(<<"docs_domain">>, Map) orelse Mine(maps:get(<<"docs_domain">>, Map)),
         <<"a domain starting with ", Pre/binary>>},
        {<<"tools">>, lists:all(fun(T) -> lists:member(T, ?CLIENT_TOOLS) end, Ids(<<"tools">>)),
         iolist_to_binary([<<"only ">>, lists:join(<<", ">>, ?CLIENT_TOOLS)])},
        {<<"mcp_tools">>, Ids(<<"mcp_tools">>) =:= [], <<"MCP tools are set up by the operator">>},
        {<<"mcp_writes">>, maps:get(<<"mcp_writes">>, Map, false) =/= true, <<"MCP tools are set up by the operator">>},
        {<<"api_base_url">>, case maps:get(<<"api_base_url">>, Map, undefined) of
                                 undefined -> true;
                                 U -> is_binary(U)
                             end,
         <<"a URL">>}],
    case [{F, W} || {F, false, W} <- Checks] of
        [] -> ok;
        [{F, W} | _] -> {error, F, W}
    end.

reply(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req).

fmt(T) -> iolist_to_binary(io_lib:format("~p", [T])).


%% A chat request's own work settings (validated as a profile's are).
work_opts(In) ->
    R = case maps:get(<<"max_tool_rounds">>, In, undefined) of
            N when is_integer(N), N >= 1, N =< 30 -> #{max_tool_rounds => N};
            _ -> #{}
        end,
    %% an answer that must be exact asks for temperature 0 (device_profiles)
    Temp = case maps:get(<<"temperature">>, In, undefined) of
               Tv when is_number(Tv), Tv >= 0, Tv =< 2 -> #{temperature => Tv};
               _ -> #{}
           end,
    S = case maps:get(<<"output_schema">>, In, undefined) of
            Sc when is_map(Sc) -> case maps:is_key(<<"type">>, Sc) andalso byte_size(jsx:encode(Sc)) =< 16384 of
                                      true -> #{output_schema => Sc};
                                      false -> #{}
                                  end;
            _ -> #{}
        end,
    %% tools for this request only, from a template the operator configured
    %% (tools_mcp task servers): {"name": "code", "params": {"worktree": ...}}
    T = case maps:get(<<"task_tools">>, In, undefined) of
            #{<<"name">> := TName, <<"params">> := TParams} when is_binary(TName), is_map(TParams) ->
                #{task_tools => {TName, maps:filter(fun(_, V) -> is_binary(V) end, TParams)}};
            _ -> #{}
        end,
    {ok, maps:merge(maps:merge(maps:merge(R, S), T), Temp)}.
