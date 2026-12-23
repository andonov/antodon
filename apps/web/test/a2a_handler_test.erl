%%% a2a_handler_test.erl — eagent's instances as A2A 1.0 agents over
%%% JSON-RPC: the Agent Cards, the protocol's errors (the version first), a
%%% message answered as a completed task, a task continued in its context,
%%% returnImmediately then GetTask, ListTasks with paging, CancelTask, the
%%% tenant on /a2a, and a team kept to its own instances.
-module(a2a_handler_test).
-include_lib("eunit/include/eunit.hrl").

-define(L, a2a_handler_test_listener).

a2a_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [{N, F} || {N, F} <- [
        {"the instance's Agent Card and the node's", fun cards/0},
        {"the protocol's errors, the version first", fun errors/0},
        {"a message answered: a completed task with its answer", fun send/0},
        {"a task continued keeps its context", fun continue/0},
        {"returnImmediately, then GetTask", fun immediate/0},
        {"ListTasks by context, a page at a time", fun listing/0},
        {"CancelTask: a running task, not an ended one", fun cancel/0},
        {"the instance named by tenant on /a2a", fun tenant/0},
        {"a team reaches only its own instances", fun team/0},
        {"the agent network: admitted, the caller's task, a signed receipt (D2)", fun net/0}]] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/a2a_" ++ integer_to_list(os:system_time(microsecond))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    os:putenv("AGENTS_PROFILES_DIR", Dir),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    [catch gen_server:stop(N) || N <- [agent_tools, device_profiles, eagent_jobs], whereis(N) =/= undefined],
    [begin {ok, P} = F(), unlink(P) end || F <- [fun() -> agent_tools:start_link(#{}) end, fun device_profiles:start_link/0,
                                                 fun eagent_jobs:start_link/0]],
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"pump-a">>, <<"name">> => <<"Pump A">>, <<"kind">> => <<"device">>,
                                            <<"metrics">> => [#{<<"name">> => <<"pressure_bar">>}]}),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"tu-valve">>, <<"name">> => <<"Team valve">>, <<"kind">> => <<"device">>}),
    ets:new(a2a_test_calls, [named_table, public, bag]),
    meck:new(eagent_chat, [passthrough, no_link]),
    meck:expect(eagent_chat, chat, fun(Id, Msg, Opts) ->
        ets:insert(a2a_test_calls, {Id, Msg, Opts}),
        case Msg of <<"slow", _/binary>> -> timer:sleep(1500); _ -> ok end,
        {ok, #{reply => <<"Pressure is 4.2 bar.">>, path => deep}} end),
    meck:new(nova_auth, [passthrough, no_link]),
    Routes = [{"/.well-known/agent-card.json", a2a_handler, []}, {"/a2a", a2a_handler, []},
              {"/a2a/:id", a2a_handler, []}, {"/a2a/:id/.well-known/agent-card.json", a2a_handler, []},
              {"/averato-agent/v1/agents/:agent/a2a", a2a_handler, {network, eagent_a2a_net}}],
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', Routes}])}}),
    Dir.

cleanup(Dir) ->
    cowboy:stop_listener(?L), meck:unload(), ets:delete(a2a_test_calls),
    [catch gen_server:stop(N) || N <- [eagent_jobs, device_profiles, agent_tools]],
    os:unsetenv("AGENTS_PROFILES_DIR"), file:del_dir_r(Dir).

url(Path) -> "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ Path.

get_json(Path) ->
    {ok, {{_, Code, _}, _, B}} = httpc:request(get, {url(Path), []}, [], [{body_format, binary}]),
    {Code, jsx:decode(B, [return_maps])}.

rpc(Path, Method, Params) -> rpc(Path, Method, Params, [{"a2a-version", "1.0"}]).
rpc(Path, Method, Params, Hdrs) ->
    Body = jsx:encode(#{jsonrpc => <<"2.0">>, id => 7, method => Method, params => Params}),
    {ok, {{_, 200, _}, _, B}} = httpc:request(post, {url(Path), Hdrs, "application/json", Body}, [], [{body_format, binary}]),
    jsx:decode(B, [return_maps]).

%% The agent network's endpoint: eagent_a2a_net's admission (tested on its
%% own, with real keys, in eagent_a2a_net_test) mocked here; what the handler
%% does with it: refusals named, the task the caller's alone, the receipt.
net() ->
    %% the agent network is the averato app's (eAgent 0.6.0), not in Antodon's tree
    case code:which(eagent_a2a_net) of
        non_existing -> ?debugMsg("SKIPPED: the agent network (eagent_a2a_net) is not in this tree");
        _ -> net1()
    end.

net1() ->
    meck:new(eagent_a2a_net, [no_link]),
    meck:expect(eagent_a2a_net, admit, fun
        (<<"pump-a">>, _, #{<<"metadata">> := #{<<"fvllmp">> := #{<<"who">> := C}}}) ->
            {ok, #{caller => C, request_sha => <<"rsha">>, depth => 0, parent => <<"-">>, membership => #{}}};
        (_, _, _) -> {error, <<"bundle_required">>} end),
    meck:expect(eagent_a2a_net, receipt, fun(<<"pump-a">>, C, T, <<"rsha">>, Arts, completed) ->
        {ok, #{<<"statement">> => <<"fvllmp-a2a-receipt|t|", C/binary, "|", T/binary>>, <<"artifacts">> => Arts}} end),
    try
        Path = "/averato-agent/v1/agents/pump-a/a2a",
        %% refused: the reason in the error's data
        #{<<"error">> := #{<<"code">> := -32003, <<"data">> := #{<<"fvllmp">> := <<"bundle_required">>}}} =
            rpc(Path, <<"SendMessage">>, #{<<"message">> => msg(<<"x">>)}, []),
        %% admitted, with no A2A-Version header and a 0.3-shaped part: answered, with a receipt
        Meta = fun(C) -> #{<<"fvllmp">> => #{<<"who">> => C}} end,
        P = #{<<"message">> => #{<<"messageId">> => <<"n1">>, <<"role">> => <<"user">>,
                                 <<"parts">> => [#{<<"kind">> => <<"text">>, <<"text">> => <<"pressure?">>}]},
              <<"metadata">> => Meta(<<"did:fvllmp:caller">>)},
        #{<<"result">> := #{<<"task">> := #{<<"id">> := T, <<"status">> := #{<<"state">> := <<"TASK_STATE_COMPLETED">>},
                                            <<"artifacts">> := Arts},
                            <<"metadata">> := #{<<"fvllmp">> := #{<<"receipt">> := #{<<"artifacts">> := Arts}}}}} =
            rpc(Path, <<"SendMessage">>, P, []),
        [{_, <<"pressure?">>, #{requester := <<"did:fvllmp:caller">>}} | _] =
            [X || {<<"pump-a">>, <<"pressure?">>, _} = X <- ets:tab2list(a2a_test_calls)],
        %% the task is that caller's: another member can't read it
        #{<<"result">> := #{<<"id">> := T}} =
            rpc(Path, <<"GetTask">>, #{<<"id">> => T, <<"metadata">> => Meta(<<"did:fvllmp:caller">>)}, []),
        #{<<"error">> := #{<<"code">> := -32001}} =
            rpc(Path, <<"GetTask">>, #{<<"id">> => T, <<"metadata">> => Meta(<<"did:fvllmp:other">>)}, []),
        %% only SendMessage and GetTask on the network
        #{<<"error">> := #{<<"code">> := -32601}} = rpc(Path, <<"ListTasks">>, #{}, [])
    after
        meck:unload(eagent_a2a_net)
    end.

msg(Text) -> msg(Text, #{}).
msg(Text, Extra) -> Extra#{<<"messageId">> => <<"m-", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
                           <<"role">> => <<"ROLE_USER">>, <<"parts">> => [#{<<"text">> => Text}]}.

cards() ->
    {200, C} = get_json("/a2a/pump-a/.well-known/agent-card.json"),
    ?assertMatch(#{<<"name">> := <<"Pump A">>,
                   <<"supportedInterfaces">> := [#{<<"protocolBinding">> := <<"JSONRPC">>, <<"protocolVersion">> := <<"1.0">>}],
                   <<"capabilities">> := #{<<"streaming">> := false, <<"pushNotifications">> := false},
                   <<"securitySchemes">> := #{<<"bearer">> := #{<<"httpAuthSecurityScheme">> := #{<<"scheme">> := <<"Bearer">>}}},
                   <<"skills">> := [#{<<"id">> := <<"pump-a">>, <<"tags">> := [<<"device">>, <<"pressure_bar">>]}]}, C),
    [#{<<"url">> := U}] = maps:get(<<"supportedInterfaces">>, C),
    ?assertNotEqual(nomatch, binary:match(U, <<"/a2a/pump-a">>)),
    {404, _} = get_json("/a2a/nobody/.well-known/agent-card.json"),
    {200, N} = get_json("/.well-known/agent-card.json"),
    Tenants = lists:sort([maps:get(<<"tenant">>, I) || I <- maps:get(<<"supportedInterfaces">>, N)]),
    ?assertEqual([<<"pump-a">>, <<"tu-valve">>], Tenants).

errors() ->
    %% no A2A-Version header: 0.3 assumed, which eagent does not speak
    #{<<"error">> := #{<<"code">> := -32009, <<"data">> := #{<<"supported">> := [<<"1.0">>]}}} =
        rpc("/a2a/pump-a", <<"SendMessage">>, #{<<"message">> => msg(<<"hi">>)}, []),
    {ok, {{_, 200, _}, _, B}} = httpc:request(post, {url("/a2a/pump-a"), [{"a2a-version", "1.0"}], "application/json", <<"{nope">>}, [], [{body_format, binary}]),
    ?assertMatch(#{<<"error">> := #{<<"code">> := -32700}}, jsx:decode(B, [return_maps])),
    {ok, {{_, 200, _}, _, B2}} = httpc:request(post, {url("/a2a/pump-a"), [{"a2a-version", "1.0"}], "application/json", <<"{\"x\":1}">>}, [], [{body_format, binary}]),
    ?assertMatch(#{<<"error">> := #{<<"code">> := -32600}}, jsx:decode(B2, [return_maps])),
    #{<<"error">> := #{<<"code">> := -32601}} = rpc("/a2a/pump-a", <<"Nope">>, #{}),
    #{<<"error">> := #{<<"code">> := -32602}} = rpc("/a2a/nobody", <<"SendMessage">>, #{<<"message">> => msg(<<"hi">>)}),
    #{<<"error">> := #{<<"code">> := -32005}} =
        rpc("/a2a/pump-a", <<"SendMessage">>, #{<<"message">> => #{<<"messageId">> => <<"x">>, <<"role">> => <<"ROLE_USER">>,
                                                                   <<"parts">> => [#{<<"url">> => <<"https://x/a.png">>}]}}),
    #{<<"error">> := #{<<"code">> := -32004}} = rpc("/a2a/pump-a", <<"SendStreamingMessage">>, #{}),
    #{<<"error">> := #{<<"code">> := -32003}} = rpc("/a2a/pump-a", <<"CreateTaskPushNotificationConfig">>, #{}),
    #{<<"error">> := #{<<"code">> := -32007}} = rpc("/a2a/pump-a", <<"GetExtendedAgentCard">>, #{}),
    #{<<"error">> := #{<<"code">> := -32001}} = rpc("/a2a/pump-a", <<"GetTask">>, #{<<"id">> => <<"job_none">>}).

send() ->
    #{<<"id">> := 7, <<"result">> := #{<<"task">> := T}} =
        rpc("/a2a/pump-a", <<"SendMessage">>, #{<<"message">> => msg(<<"What is the pressure?">>)}),
    ?assertMatch(#{<<"status">> := #{<<"state">> := <<"TASK_STATE_COMPLETED">>,
                                     <<"message">> := #{<<"role">> := <<"ROLE_AGENT">>, <<"parts">> := [#{<<"text">> := <<"Pressure is 4.2 bar.">>}]}},
                   <<"artifacts">> := [#{<<"artifactId">> := <<"answer">>, <<"parts">> := [#{<<"text">> := <<"Pressure is 4.2 bar.">>}]}],
                   <<"history">> := [#{<<"role">> := <<"ROLE_USER">>}, #{<<"role">> := <<"ROLE_AGENT">>}],
                   <<"metadata">> := #{<<"instance">> := <<"pump-a">>, <<"path">> := <<"deep">>}}, T),
    Ctx = maps:get(<<"contextId">>, T),
    ?assert(byte_size(Ctx) >= 32),
    %% the instance chats in the task's context
    ?assert(lists:any(fun({<<"pump-a">>, <<"What is the pressure?">>, #{conversation := C}}) -> C =:= <<"a2a:", Ctx/binary>>;
                         (_) -> false end, ets:tab2list(a2a_test_calls))),
    %% historyLength
    #{<<"result">> := #{<<"history">> := [#{<<"role">> := <<"ROLE_AGENT">>}]}} =
        rpc("/a2a/pump-a", <<"GetTask">>, #{<<"id">> => maps:get(<<"id">>, T), <<"historyLength">> => 1}).

continue() ->
    #{<<"result">> := #{<<"task">> := T1}} = rpc("/a2a/pump-a", <<"SendMessage">>, #{<<"message">> => msg(<<"first">>)}),
    #{<<"result">> := #{<<"task">> := T2}} =
        rpc("/a2a/pump-a", <<"SendMessage">>, #{<<"message">> => msg(<<"and then?">>, #{<<"taskId">> => maps:get(<<"id">>, T1)})}),
    ?assertEqual(maps:get(<<"contextId">>, T1), maps:get(<<"contextId">>, T2)),
    ?assertNotEqual(maps:get(<<"id">>, T1), maps:get(<<"id">>, T2)),
    %% a context given by the client is kept
    #{<<"result">> := #{<<"task">> := #{<<"contextId">> := <<"ctx-mine">>}}} =
        rpc("/a2a/pump-a", <<"SendMessage">>, #{<<"message">> => msg(<<"hi">>, #{<<"contextId">> => <<"ctx-mine">>})}).

immediate() ->
    #{<<"result">> := #{<<"task">> := #{<<"id">> := Id, <<"status">> := #{<<"state">> := <<"TASK_STATE_WORKING">>}}}} =
        rpc("/a2a/pump-a", <<"SendMessage">>, #{<<"message">> => msg(<<"slow one">>),
                                                <<"configuration">> => #{<<"returnImmediately">> => true}}),
    timer:sleep(1800),
    #{<<"result">> := #{<<"status">> := #{<<"state">> := <<"TASK_STATE_COMPLETED">>}}} =
        rpc("/a2a/pump-a", <<"GetTask">>, #{<<"id">> => Id}).

listing() ->
    [rpc("/a2a/pump-a", <<"SendMessage">>, #{<<"message">> => msg(<<"n">>, #{<<"contextId">> => <<"ctx-list">>})}) || _ <- [1, 2, 3]],
    #{<<"result">> := #{<<"tasks">> := P1, <<"totalSize">> := 3, <<"nextPageToken">> := Next, <<"pageSize">> := 2}} =
        rpc("/a2a/pump-a", <<"ListTasks">>, #{<<"contextId">> => <<"ctx-list">>, <<"pageSize">> => 2}),
    ?assertEqual(2, length(P1)),
    #{<<"result">> := #{<<"tasks">> := [_], <<"nextPageToken">> := <<>>}} =
        rpc("/a2a/pump-a", <<"ListTasks">>, #{<<"contextId">> => <<"ctx-list">>, <<"pageSize">> => 2, <<"pageToken">> => Next}),
    #{<<"result">> := #{<<"totalSize">> := 3}} =
        rpc("/a2a/pump-a", <<"ListTasks">>, #{<<"contextId">> => <<"ctx-list">>, <<"status">> => <<"TASK_STATE_COMPLETED">>}).

cancel() ->
    #{<<"result">> := #{<<"task">> := #{<<"id">> := Id}}} =
        rpc("/a2a/pump-a", <<"SendMessage">>, #{<<"message">> => msg(<<"slow to cancel">>),
                                                <<"configuration">> => #{<<"returnImmediately">> => true}}),
    #{<<"result">> := #{<<"status">> := #{<<"state">> := <<"TASK_STATE_CANCELED">>}}} =
        rpc("/a2a/pump-a", <<"CancelTask">>, #{<<"id">> => Id}),
    timer:sleep(1700),
    %% still canceled once its process would have ended; and an ended task can't be canceled
    #{<<"result">> := #{<<"status">> := #{<<"state">> := <<"TASK_STATE_CANCELED">>}}} =
        rpc("/a2a/pump-a", <<"GetTask">>, #{<<"id">> => Id}),
    #{<<"error">> := #{<<"code">> := -32002}} = rpc("/a2a/pump-a", <<"CancelTask">>, #{<<"id">> => Id}).

tenant() ->
    #{<<"result">> := #{<<"task">> := #{<<"metadata">> := #{<<"instance">> := <<"pump-a">>}}}} =
        rpc("/a2a", <<"SendMessage">>, #{<<"tenant">> => <<"pump-a">>, <<"message">> => msg(<<"via tenant">>)}),
    #{<<"error">> := #{<<"code">> := -32602}} = rpc("/a2a", <<"SendMessage">>, #{<<"message">> => msg(<<"no tenant">>)}).

team() ->
    meck:expect(nova_auth, client, fun(_) -> #{name => <<"TU team">>, prefix => <<"tu-">>} end),
    try
        #{<<"error">> := #{<<"code">> := -32602}} = rpc("/a2a/pump-a", <<"SendMessage">>, #{<<"message">> => msg(<<"not mine">>)}),
        #{<<"result">> := #{<<"task">> := _}} = rpc("/a2a/tu-valve", <<"SendMessage">>, #{<<"message">> => msg(<<"mine">>)}),
        {404, _} = get_json("/a2a/pump-a/.well-known/agent-card.json"),
        {200, N} = get_json("/.well-known/agent-card.json"),
        ?assertEqual([<<"tu-valve">>], [maps:get(<<"tenant">>, I) || I <- maps:get(<<"supportedInterfaces">>, N)])
    after
        meck:delete(nova_auth, client, 1)
    end.
