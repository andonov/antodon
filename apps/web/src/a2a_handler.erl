%% a2a_handler.erl — eagent's instances as A2A agents: the Agent2Agent
%% protocol, version 1.0 (a2a-protocol.org), its JSON-RPC binding.
%%
%%   GET  /a2a/:id/.well-known/agent-card.json   the instance's Agent Card
%%   GET  /.well-known/agent-card.json           this node's: every instance
%%                                               the caller may reach, one
%%                                               interface each (tenant = id)
%%   POST /a2a/:id                               JSON-RPC 2.0, A2A 1.0
%%   POST /a2a                                   the same, the instance named
%%                                               by params.tenant
%%
%% Methods: SendMessage (waits for the answer unless
%% configuration.returnImmediately), GetTask, ListTasks, CancelTask.
%% SendStreamingMessage and SubscribeToTask answer UnsupportedOperationError,
%% the push notification methods PushNotificationNotSupportedError,
%% GetExtendedAgentCard ExtendedAgentCardNotConfiguredError: the card says
%% streaming, push notifications and an extended card are off.
%%
%% A task is an eagent job (eagent_jobs) of the instance, kept as jobs are
%% (in memory, a day); its context is a conversation of the instance, so a
%% context keeps its history. A message's text parts (and data parts, as
%% JSON) are the request; the answer is the task's artifact and its status
%% message.
%%
%% Version: the A2A-Version header must be 1.0; without it the spec assumes
%% 0.3, which eagent does not speak (VersionNotSupportedError says so).
%% Security: a Bearer token, as every eagent API (nova_auth): the operator's,
%% a person's or a team's; a team reaches only its instances.
%%
%% An agent network's route (a domain's extension: the Averato network's, with no eAgent
%% token), its options {network, Mod}:
%%
%%   POST <the route>     SendMessage, GetTask
%%
%% Each request is admitted by Mod:admit(Id, Method, Params) (for the Averato network,
%% eagent_a2a_net: the caller's membership and grant, the session key, the signed
%% request, nonce, depth, cycle); its tasks are the caller's alone; a final task carries
%% the target's signed receipt (Mod:receipt/6) in result.metadata.fvllmp.receipt. A2A 0.3 text parts ({kind,
%% text}) are read too, and the A2A-Version header may be absent.
-module(a2a_handler).
-export([init/2]).
-export([task_view/2]).   %% for tests

-define(VERSION, <<"1.0">>).
-define(WAIT_MS, 1_500_000).          %% a held-open chat may take 25 minutes
-define(MAX_TEXT, 100_000).

init(Req0, {network, Mod} = Net) ->
    Id = cowboy_req:binding(agent, Req0),
    Req = case cowboy_req:method(Req0) of
        <<"POST">> -> rpc_net(Mod, Id, Req0);
        _ -> json(405, #{error => <<"POST JSON-RPC">>}, Req0)
    end,
    {ok, Req, Net};
init(Req0, State) ->
    Id = cowboy_req:binding(id, Req0),
    Req = case {cowboy_req:method(Req0), card_path(Req0)} of
        {<<"GET">>, true} when Id =:= undefined -> json(200, node_card(Req0), Req0);
        {<<"GET">>, true} ->
            case visible(Id, Req0) of
                {ok, P} -> json(200, instance_card(P, Req0), Req0);
                error -> json(404, #{error => <<"no such agent">>}, Req0)
            end;
        {<<"POST">>, false} -> rpc(Id, Req0);
        _ -> json(405, #{error => <<"GET an agent card, or POST JSON-RPC">>}, Req0)
    end,
    {ok, Req, State}.

card_path(Req) ->
    lists:suffix([<<".well-known">>, <<"agent-card.json">>], binary:split(cowboy_req:path(Req), <<"/">>, [global, trim_all])).

%% -- JSON-RPC ---------------------------------------------------------------

rpc(PathId, Req0) ->
    {ok, Body, Req} = read_body(Req0, <<>>),
    case catch jsx:decode(Body, [return_maps]) of
        {'EXIT', _} -> reply(null, {error, -32700, <<"Invalid JSON payload">>}, Req);
        #{<<"jsonrpc">> := <<"2.0">>, <<"method">> := M} = Call when is_binary(M) ->
            RpcId = maps:get(<<"id">>, Call, null),
            Params = case maps:get(<<"params">>, Call, #{}) of P when is_map(P) -> P; _ -> #{} end,
            reply(RpcId, version(Req, fun() -> call(M, agent(PathId, Params), Params, Req) end), Req);
        _ -> reply(null, {error, -32600, <<"Request payload validation error">>}, Req)
    end.

%% A request from another member of the agent network: admitted first, then
%% handled as any A2A call, as the caller's; a final task gets a receipt.
rpc_net(Mod, Id, Req0) ->
    {ok, Body, Req} = read_body(Req0, <<>>),
    case catch jsx:decode(Body, [return_maps]) of
        #{<<"jsonrpc">> := <<"2.0">>, <<"method">> := M} = Call when M =:= <<"SendMessage">>; M =:= <<"GetTask">> ->
            RpcId = maps:get(<<"id">>, Call, null),
            Params = case maps:get(<<"params">>, Call, #{}) of P when is_map(P) -> P; _ -> #{} end,
            case Mod:admit(Id, M, Params) of
                {error, Code} ->
                    reply(RpcId, {error, -32003, <<"Refused by the agent network's checks: ", Code/binary>>,
                                  #{<<"fvllmp">> => Code}}, Req);
                {ok, A} ->
                    Req1 = Req#{a2a_network => A},
                    reply(RpcId, with_receipt(Mod, Id, A, call(M, Id, Params, Req1)), Req1)
            end;
        #{<<"jsonrpc">> := <<"2.0">>, <<"method">> := M} = Call when is_binary(M) ->
            reply(maps:get(<<"id">>, Call, null), {error, -32601, <<"Method not found on the agent network: SendMessage, GetTask">>}, Req);
        {'EXIT', _} -> reply(null, {error, -32700, <<"Invalid JSON payload">>}, Req);
        _ -> reply(null, {error, -32600, <<"Request payload validation error">>}, Req)
    end.

with_receipt(Mod, Id, #{caller := Caller, request_sha := RSha}, {ok, #{<<"task">> := #{<<"id">> := TaskId} = T} = Res}) ->
    case final(maps:get(<<"state">>, maps:get(<<"status">>, T, #{}), undefined)) of
        none -> {ok, Res};
        State ->
            case Mod:receipt(Id, Caller, TaskId, RSha, maps:get(<<"artifacts">>, T, []), State) of
                {ok, R} -> {ok, Res#{<<"metadata">> => #{<<"fvllmp">> => #{<<"receipt">> => R}}}};
                _ -> {ok, Res}
            end
    end;
with_receipt(_, _, _, Other) -> Other.

final(<<"TASK_STATE_COMPLETED">>) -> completed;
final(<<"TASK_STATE_FAILED">>) -> failed;
final(<<"TASK_STATE_CANCELED">>) -> canceled;
final(<<"TASK_STATE_REJECTED">>) -> rejected;
final(_) -> none.

version(Req, Fun) ->
    case string:trim(cowboy_req:header(<<"a2a-version">>, Req, <<>>)) of
        V when V =:= ?VERSION; V =:= <<"1">> -> Fun();
        V -> {error, -32009, <<"A2A version not supported: eagent speaks A2A 1.0; send the header A2A-Version: 1.0">>,
              #{<<"requested">> => case V of <<>> -> <<"0.3 (no A2A-Version header)">>; _ -> V end,
                <<"supported">> => [?VERSION]}}
    end.

%% The instance a call is for: the path's, else params.tenant.
agent(undefined, Params) -> maps:get(<<"tenant">>, Params, undefined);
agent(Id, _) -> Id.

call(<<"SendMessage">>, Agent, P, Req) -> with_agent(Agent, Req, fun(Prof) -> send(Prof, P, Req) end);
call(<<"GetTask">>, Agent, P, Req) ->
    with_agent(Agent, Req, fun(#{<<"id">> := I}) ->
        case task(I, maps:get(<<"id">>, P, undefined), Req) of
            {ok, J} -> {ok, task_view(J, maps:get(<<"historyLength">>, P, undefined))};
            E -> E
        end
    end);
call(<<"ListTasks">>, Agent, P, Req) -> with_agent(Agent, Req, fun(Prof) -> list(Prof, P, Req) end);
call(<<"CancelTask">>, Agent, P, Req) ->
    with_agent(Agent, Req, fun(#{<<"id">> := I}) ->
        T = maps:get(<<"id">>, P, undefined),
        case task(I, T, Req) of
            {ok, _} ->
                case eagent_jobs:cancel(I, owner(Req), T) of
                    ok -> {ok, J} = eagent_jobs:get(I, owner(Req), T), {ok, task_view(J, undefined)};
                    {error, finished} -> {error, -32002, <<"Task cannot be canceled: it has ended">>};
                    {error, not_found} -> not_found()
                end;
            E -> E
        end
    end);
call(M, _, _, _) when M =:= <<"SendStreamingMessage">>; M =:= <<"SubscribeToTask">> ->
    {error, -32004, <<"Streaming is not supported by this agent (capabilities.streaming is false)">>};
call(<<"GetExtendedAgentCard">>, _, _, _) ->
    {error, -32007, <<"This agent has no extended Agent Card">>};
call(M, _, _, _) when M =:= <<"CreateTaskPushNotificationConfig">>; M =:= <<"GetTaskPushNotificationConfig">>;
                      M =:= <<"ListTaskPushNotificationConfigs">>; M =:= <<"DeleteTaskPushNotificationConfig">> ->
    {error, -32003, <<"Push notifications are not supported by this agent">>};
call(_, _, _, _) ->
    {error, -32601, <<"Method not found">>}.

with_agent(undefined, _, _) -> {error, -32602, <<"Invalid parameters: which agent? POST /a2a/<instance>, or params.tenant">>};
with_agent(Id, Req, Fun) ->
    case visible(Id, Req) of
        {ok, P} -> Fun(P);
        error -> {error, -32602, <<"Invalid parameters: no such agent">>}
    end.

%% -- SendMessage ---------------------------------------------------------------

send(#{<<"id">> := I}, P, Req) ->
    Msg = maps:get(<<"message">>, P, undefined),
    Conf = case maps:get(<<"configuration">>, P, #{}) of C when is_map(C) -> C; _ -> #{} end,
    case {Msg, text_of(Msg)} of
        {M, _} when not is_map(M) -> {error, -32602, <<"Invalid parameters: message is required">>};
        {_, none} -> {error, -32005, <<"Content type not supported: send text (or data) parts">>};
        {_, too_long} -> {error, -32602, <<"Invalid parameters: the message is too long">>};
        {_, Text} ->
            case continued(I, Msg, Req) of
                {error, _, _} = E -> E;
                {ok, Ctx} ->
                    Owner = owner(Req),
                    Opts = #{conversation => <<"a2a:", Ctx/binary>>, requester => requester(Req)},
                    UserMsg = Msg#{<<"contextId">> => Ctx, <<"role">> => <<"ROLE_USER">>},
                    Meta = #{requester => maps:get(requester, Opts),
                             a2a => #{context_id => Ctx, message => UserMsg}},
                    case eagent_jobs:start(I, Owner, fun() -> eagent_chat:chat(I, Text, Opts) end, Meta) of
                        {ok, Job} ->
                            Hist = maps:get(<<"historyLength">>, Conf, undefined),
                            J = case maps:get(<<"returnImmediately">>, Conf, false) of
                                true -> {ok, J0} = eagent_jobs:get(I, Owner, Job), J0;
                                _ -> wait(I, Owner, Job, ?WAIT_MS div 200)
                            end,
                            {ok, #{<<"task">> => task_view(J, Hist)}};
                        {error, busy} ->
                            {error, -32603, <<"Internal error: too many tasks running for this agent; try again soon">>}
                    end
            end
    end.

%% A message's context: its own, the one of the task it continues, or new.
continued(I, Msg, Req) ->
    case maps:get(<<"taskId">>, Msg, <<>>) of
        T when is_binary(T), T =/= <<>> ->
            case task(I, T, Req) of
                {ok, #{a2a := #{context_id := Ctx}}} -> {ok, Ctx};
                E -> E
            end;
        _ ->
            case maps:get(<<"contextId">>, Msg, <<>>) of
                C when is_binary(C), C =/= <<>>, byte_size(C) =< 128 -> {ok, C};
                _ -> {ok, uuid()}
            end
    end.

text_of(#{<<"parts">> := Parts}) when is_list(Parts) ->
    Texts = [case P of
                 #{<<"text">> := T} when is_binary(T) -> T;
                 #{<<"data">> := D} -> jsx:encode(D);
                 _ -> skip
             end || P <- Parts, is_map(P)],
    case [T || T <- Texts, T =/= skip] of
        [] -> none;
        L -> case iolist_to_binary(lists:join(<<"\n\n">>, L)) of
                 B when byte_size(B) > ?MAX_TEXT -> too_long;
                 B -> B
             end
    end;
text_of(_) -> none.

wait(I, Owner, Job, 0) -> {ok, J} = eagent_jobs:get(I, Owner, Job), J;
wait(I, Owner, Job, N) ->
    case eagent_jobs:get(I, Owner, Job) of
        {ok, #{status := running}} -> timer:sleep(200), wait(I, Owner, Job, N - 1);
        {ok, J} -> J
    end.

%% -- tasks -------------------------------------------------------------------------

task(I, T, Req) when is_binary(T) ->
    case eagent_jobs:get(I, owner(Req), T) of
        {ok, #{a2a := _} = J} -> {ok, J};
        _ -> not_found()
    end;
task(_, _, _) -> not_found().

not_found() -> {error, -32001, <<"Task not found">>}.

list(#{<<"id">> := I}, P, Req) ->
    Owner = owner(Req),
    Ctx = maps:get(<<"contextId">>, P, <<>>),
    State = maps:get(<<"status">>, P, <<>>),
    Size = case maps:get(<<"pageSize">>, P, 50) of S when is_integer(S), S >= 1 -> min(S, 100); _ -> 50 end,
    From = case catch binary_to_integer(maps:get(<<"pageToken">>, P, <<"0">>)) of N when is_integer(N), N >= 0 -> N; _ -> 0 end,
    All = [J || #{a2a := #{context_id := C}} = J <- eagent_jobs:list(I, Owner),
                Ctx =:= <<>> orelse C =:= Ctx,
                State =:= <<>> orelse state(J) =:= State],
    Page = lists:sublist(All, From + 1, Size),
    Full = maps:get(<<"includeArtifacts">>, P, false) =:= true,
    Tasks = [task_view(case Full of
                           true -> {ok, F} = eagent_jobs:get(I, Owner, maps:get(id, J)), F;
                           false -> J
                       end, maps:get(<<"historyLength">>, P, undefined)) || J <- Page],
    {ok, #{<<"tasks">> => Tasks, <<"pageSize">> => Size, <<"totalSize">> => length(All),
           <<"nextPageToken">> => case From + Size < length(All) of true -> integer_to_binary(From + Size); false -> <<>> end}}.

%% A job as an A2A Task.
-spec task_view(map(), integer() | undefined) -> map().
task_view(#{id := Id, instance := I, a2a := #{context_id := Ctx, message := UserMsg}} = J, HistLen) ->
    Answer = case J of
        #{status := done, result := #{reply := R}} when is_binary(R) -> R;
        #{status := done, result := R} when is_binary(R) -> R;
        #{status := failed, error := E} -> iolist_to_binary(io_lib:format("The agent could not answer: ~0p", [E]));
        #{status := canceled} -> <<"Canceled.">>;
        _ -> undefined
    end,
    AgentMsg = case Answer of
        undefined -> undefined;
        _ -> #{<<"messageId">> => <<Id/binary, "-answer">>, <<"contextId">> => Ctx, <<"taskId">> => Id,
               <<"role">> => <<"ROLE_AGENT">>, <<"parts">> => [#{<<"text">> => Answer, <<"mediaType">> => <<"text/plain">>}]}
    end,
    History = [M || M <- [UserMsg#{<<"taskId">> => Id}, AgentMsg], M =/= undefined],
    Status0 = #{<<"state">> => state(J),
                <<"timestamp">> => iso(maps:get(finished_at, J, maps:get(started_at, J)))},
    Status = case AgentMsg of undefined -> Status0; _ -> Status0#{<<"message">> => AgentMsg} end,
    T0 = #{<<"id">> => Id, <<"contextId">> => Ctx, <<"status">> => Status,
           <<"history">> => keep(History, HistLen),
           <<"metadata">> => #{<<"instance">> => I}},
    case {maps:get(status, J), Answer} of
        {done, A} when is_binary(A) ->
            Path = case J of #{result := #{path := Pa}} -> Pa; _ -> null end,
            T0#{<<"artifacts">> => [#{<<"artifactId">> => <<"answer">>, <<"name">> => <<"answer">>,
                                      <<"parts">> => [#{<<"text">> => A, <<"mediaType">> => <<"text/plain">>}]}],
                <<"metadata">> => #{<<"instance">> => I, <<"path">> => Path}};
        _ -> T0
    end.

state(#{status := running}) -> <<"TASK_STATE_WORKING">>;
state(#{status := done}) -> <<"TASK_STATE_COMPLETED">>;
state(#{status := failed}) -> <<"TASK_STATE_FAILED">>;
state(#{status := canceled}) -> <<"TASK_STATE_CANCELED">>;
state(_) -> <<"TASK_STATE_UNSPECIFIED">>.

keep(H, undefined) -> H;
keep(_, 0) -> [];
keep(H, N) when is_integer(N), N > 0 -> lists:nthtail(max(0, length(H) - N), H);
keep(H, _) -> H.

%% -- Agent Cards ---------------------------------------------------------------------

instance_card(#{<<"id">> := I, <<"name">> := Name} = P, Req) ->
    Desc = description(P),
    #{<<"name">> => Name, <<"description">> => Desc,
      <<"supportedInterfaces">> => [#{<<"url">> => <<(base(Req))/binary, "/a2a/", I/binary>>,
                                      <<"protocolBinding">> => <<"JSONRPC">>, <<"protocolVersion">> => ?VERSION}],
      <<"version">> => version_of(),
      <<"capabilities">> => #{<<"streaming">> => false, <<"pushNotifications">> => false, <<"extendedAgentCard">> => false},
      <<"securitySchemes">> => #{<<"bearer">> => #{<<"httpAuthSecurityScheme">> => #{<<"scheme">> => <<"Bearer">>,
                                    <<"description">> => <<"an eagent token: the operator's, a person's or a team's">>}}},
      <<"securityRequirements">> => [#{<<"schemes">> => #{<<"bearer">> => #{<<"list">> => []}}}],
      <<"defaultInputModes">> => [<<"text/plain">>, <<"application/json">>],
      <<"defaultOutputModes">> => [<<"text/plain">>],
      <<"skills">> => [skill(P)]}.

node_card(Req) ->
    Ps = [P || #{<<"id">> := I} <- catch_list(fun device_profiles:list_profiles/0), {ok, P} <- [visible(I, Req)]],
    (instance_card(#{<<"id">> => <<"">>, <<"name">> => <<"eagent">>,
                     <<"description">> => <<"eagent owner agents of devices and software components on this node">>}, Req))#{
        <<"supportedInterfaces">> => [#{<<"url">> => <<(base(Req))/binary, "/a2a">>, <<"protocolBinding">> => <<"JSONRPC">>,
                                        <<"tenant">> => I, <<"protocolVersion">> => ?VERSION}
                                      || #{<<"id">> := I} <- Ps],
        <<"skills">> => [skill(P) || P <- Ps]}.

skill(#{<<"id">> := I, <<"name">> := Name} = P) ->
    #{<<"id">> => I, <<"name">> => Name, <<"description">> => description(P),
      <<"tags">> => lists:usort([K || K <- [maps:get(<<"kind">>, P, <<>>)], K =/= <<>>] ++
                                [M || #{<<"name">> := M} <- maps:get(<<"metrics">>, P, [])]),
      <<"examples">> => case maps:get(<<"public">>, P, #{}) of #{<<"examples">> := E} -> E; _ -> [] end}.

description(P) ->
    case maps:get(<<"description">>, P, undefined) of
        D when is_binary(D), D =/= <<>> -> D;
        _ -> iolist_to_binary(["The owner agent of ", maps:get(<<"name">>, P, <<"this component">>),
                               case maps:get(<<"kind">>, P, undefined) of undefined -> ""; K -> [" (", K, ")"] end,
                               ": answers about it from its documentation and live readings."])
    end.

%% -- who asks, and what they may reach ----------------------------------------------

visible(Id, Req) when is_binary(Id), Id =/= <<>> ->
    case catch device_profiles:get_profile(Id) of
        {ok, P} ->
            case nova_auth:client(Req) of
                #{prefix := Pre} -> case binary:match(Id, Pre) of {0, _} -> {ok, P}; _ -> error end;
                _ -> {ok, P}
            end;
        _ -> error
    end;
visible(_, _) -> error.

owner(#{a2a_network := #{caller := C}}) -> <<"net:", C/binary>>;
owner(Req) ->
    case nova_auth:client(Req) of #{name := C} -> C; _ -> <<"operator">> end.

requester(#{a2a_network := #{caller := C}}) -> C;
requester(Req) ->
    case {nova_auth:person(Req), nova_auth:client(Req)} of
        {Pn, _} when is_binary(Pn) -> Pn;
        {_, #{name := C}} -> C;
        _ -> null
    end.

%% -- plumbing ---------------------------------------------------------------------------

base(Req) ->
    case {os:getenv("EAGENT_PUBLIC_URL"), cowboy_req:header(<<"x-eagent-forwarded">>, Req),
          cowboy_req:header(<<"x-forwarded-host">>, Req)} of
        {U, _, _} when is_list(U), U =/= "" -> string:trim(list_to_binary(U), trailing, "/");
        %% forwarded by another node of the cluster: the address the client used
        {_, From, FHost} when is_binary(From), is_binary(FHost) ->
            <<(cowboy_req:header(<<"x-forwarded-proto">>, Req, <<"http">>))/binary, "://", FHost/binary>>;
        _ ->
            Port = cowboy_req:port(Req), Scheme = cowboy_req:scheme(Req),
            Default = (Scheme =:= <<"http">> andalso Port =:= 80) orelse (Scheme =:= <<"https">> andalso Port =:= 443),
            iolist_to_binary([Scheme, "://", cowboy_req:host(Req), case Default of true -> ""; false -> [":", integer_to_binary(Port)] end])
    end.

version_of() ->
    case application:get_key(agents, vsn) of {ok, V} -> list_to_binary(V); _ -> <<"0">> end.

uuid() ->
    <<A:32, B:16, C:16, D:16, E:48>> = crypto:strong_rand_bytes(16),
    iolist_to_binary(io_lib:format("~8.16.0b-~4.16.0b-4~3.16.0b-~4.16.0b-~12.16.0b",
                                   [A, B, C band 16#0fff, (D band 16#3fff) bor 16#8000, E])).

iso(S) when is_integer(S) -> list_to_binary(calendar:system_time_to_rfc3339(S, [{unit, second}, {offset, "Z"}]));
iso(_) -> null.

read_body(Req0, Acc) ->
    case cowboy_req:read_body(Req0, #{length => 4_000_000}) of
        {ok, B, Req} -> {ok, <<Acc/binary, B/binary>>, Req};
        {more, B, Req} when byte_size(Acc) < 4_000_000 -> read_body(Req, <<Acc/binary, B/binary>>);
        {more, _, Req} -> {ok, <<"{">>, Req}                 %% too large: answered as invalid JSON
    end.

reply(RpcId, {ok, Result}, Req) ->
    json(200, #{<<"jsonrpc">> => <<"2.0">>, <<"id">> => RpcId, <<"result">> => Result}, Req);
reply(RpcId, {error, Code, Msg}, Req) -> reply(RpcId, {error, Code, Msg, undefined}, Req);
reply(RpcId, {error, Code, Msg, Data}, Req) ->
    Err0 = #{<<"code">> => Code, <<"message">> => Msg},
    Err = case Data of undefined -> Err0; _ -> Err0#{<<"data">> => Data} end,
    json(200, #{<<"jsonrpc">> => <<"2.0">>, <<"id">> => RpcId, <<"error">> => Err}, Req).

json(Code, Body, Req) ->
    cowboy_req:reply(Code, #{<<"content-type">> => <<"application/json">>, <<"cache-control">> => <<"no-store">>},
                     jsx:encode(Body), Req).

catch_list(F) -> try F() of L when is_list(L) -> L; _ -> [] catch _:_ -> [] end.
