%%% tools_mcp_test.erl — instances get tools from an MCP server
%%%
%%% A fake MCP server (streamable HTTP, JSON-RPC) on loopback with two
%%% tools: lookup (readOnlyHint) and set_speed (no hint: may change things).
%%% It records every tools/call, so the tests see what really ran.
-module(tools_mcp_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2, info/3]).   %% cowboy handlers: the fake MCP servers (HTTP, and SSE as a loop handler)

-define(L, tools_mcp_test_server).
-define(CALLS, tools_mcp_test_calls).

mcp_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [fun tools_are_registered/0,
                fun read_only_tool_runs/0,
                fun changing_tool_needs_permission/0,
                fun changing_tool_waits_for_owner/0,
                fun fast_path_learns_only_reads/0,
                fun profile_patterns_expand/0,
                fun sse_transport_works/0,
                fun stdio_transport_works/0,
                fun timeout_per_server/0,
                fun task_servers/0] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/tools_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"},
                                                          {"AGENTS_PROCEDURES_DIR", "procedures"},
                                                          {"AGENTS_STATS_DIR", "stats"}]],
    [{ok, _} = application:ensure_all_started(A) || A <- [inets, cowboy, gun]],
    ets:new(?CALLS, [named_table, public, duplicate_bag]),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile(
                                     [{'_', [{"/mcp", ?MODULE, []}, {"/sse", ?MODULE, sse}, {"/messages", ?MODULE, []}]}])}}),
    Base = "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)),
    Url = list_to_binary(Base ++ "/mcp"),
    Stdio = case os:find_executable("python3") of
        false -> [];
        Py -> [#{name => <<"fakeio">>, transport => stdio, command => Py,
                 args => [filename:join(filename:dirname(?FILE), "fake_mcp_stdio.py")]}]
    end,
    application:load(tools),
    application:set_env(tools, mcp_servers, Stdio ++ [#{name => <<"fakesse">>, transport => sse,
                                                       url => list_to_binary(Base ++ "/sse"),
                                                       tool_timeout_ms => 300000},
                                             #{name => <<"fake">>, transport => http, url => Url},
                                             #{name => <<"Bad Name!">>, transport => http, url => Url},
                                             #{name => <<"nourl">>, transport => http}]),
    Pids = [start(M) || M <- [agent_tools, procedure_store, device_profiles, eagent_approvals, tools_mcp]],
    wait(fun() -> length([S || #{status := connected} = S <- tools_mcp:servers()]) =:= 2 + length(Stdio) end, 200),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"pump">>, <<"name">> => <<"Pump">>}),
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    cowboy:stop_listener(?L),
    ets:delete(?CALLS),
    application:unset_env(tools, mcp_servers),
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_PROCEDURES_DIR", "AGENTS_STATS_DIR"]],
    file:del_dir_r(Dir).

tools_are_registered() ->
    [Fake] = [S || #{name := <<"fake">>} = S <- tools_mcp:servers()],
    ?assertMatch(#{status := connected, tools := 2}, Fake),
    ?assertEqual([], [S || #{name := N} = S <- tools_mcp:servers(), N =/= <<"fake">>,
                           N =/= <<"fakesse">>, N =/= <<"fakeio">>]),       %% bad configs ignored
    ?assertMatch([#{name := <<"mcp__fake__lookup">>, read_only := true},
                  #{name := <<"mcp__fake__set_speed">>, read_only := false}],
                 [T || #{server := <<"fake">>} = T <- tools_mcp:tools()]),
    ?assert(lists:member(mcp__fake__lookup, agent_tools:list_tools())).

read_only_tool_runs() ->
    {ok, Text} = agent_tools:execute_tool(mcp__fake__lookup, #{<<"q">> => <<"pressure">>}),
    ?assertEqual(<<"lookup: pressure">>, Text),
    ?assertEqual([<<"lookup">>], calls()).

changing_tool_needs_permission() ->
    Args = #{<<"rpm">> => 900},
    %% not for an instance: refused
    ?assertMatch({error, {mcp_write_refused, _, _}}, agent_tools:execute_tool(mcp__fake__set_speed, Args)),
    %% for an instance whose profile does not allow writes: refused
    put(eagent_agent_id, <<"profile-pump">>),
    ?assertMatch({error, {mcp_write_refused, _, _}}, agent_tools:execute_tool(mcp__fake__set_speed, Args)),
    ?assertEqual([<<"lookup">>], calls()),
    %% allowed, no owner: runs
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"pump">>, <<"name">> => <<"Pump">>, <<"mcp_writes">> => true}),
    {ok, _} = agent_tools:execute_tool(mcp__fake__set_speed, Args),
    ?assertEqual([<<"lookup">>, <<"set_speed">>], calls()),
    erase(eagent_agent_id).

changing_tool_waits_for_owner() ->
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"pump">>, <<"name">> => <<"Pump">>, <<"mcp_writes">> => true,
                                            <<"owner">> => #{<<"name">> => <<"Ivan">>}}),
    put(eagent_agent_id, <<"profile-pump">>),
    {ok, Told} = agent_tools:execute_tool(mcp__fake__set_speed, #{<<"rpm">> => 1200}),
    erase(eagent_agent_id),
    #{<<"status">> := <<"waiting_for_owner">>, <<"approval_id">> := Id} = json:decode(Told),
    ?assertEqual(1, length([x || <<"set_speed">> <- calls()])),        %% not run yet
    {ok, #{status := <<"executed">>, result := <<"set_speed: ", _/binary>>}} =
        eagent_approvals:decide(Id, approve, <<"Ivan">>, null),
    ?assertEqual(2, length([x || <<"set_speed">> <- calls()])).

fast_path_learns_only_reads() ->
    Ok = {ok, <<"x">>},
    ?assertMatch({steps, [#{<<"tool">> := <<"mcp__fake__lookup">>}]},
                 fast_path:classify([#{tool => <<"mcp__fake__lookup">>, args => #{}, result => Ok}])),
    ?assertMatch({skip, {unsupported_tools, [<<"mcp__fake__set_speed">>]}},
                 fast_path:classify([#{tool => <<"mcp__fake__set_speed">>, args => #{}, result => Ok}])).

profile_patterns_expand() ->
    ?assertEqual([<<"mcp__fake__lookup">>, <<"mcp__fake__set_speed">>], tools_mcp:expand([<<"fake/*">>])),
    ?assertEqual([<<"mcp__fake__lookup">>], tools_mcp:expand([<<"fake/lookup">>, <<"other/*">>])),
    {error, {invalid, <<"mcp_tools">>, _}} =
        device_profiles:validate(#{<<"id">> => <<"x">>, <<"name">> => <<"X">>, <<"mcp_tools">> => [<<"no slash">>]}).

%% The older SSE transport: replies come back on the event stream.
sse_transport_works() ->
    ?assertMatch([#{status := connected, tools := 2}], [S || #{name := <<"fakesse">>} = S <- tools_mcp:servers()]),
    ?assertEqual({ok, <<"lookup: valve">>}, agent_tools:execute_tool(mcp__fakesse__lookup, #{<<"q">> => <<"valve">>})).

%% A command this node runs, speaking MCP on its stdin/stdout.
stdio_transport_works() ->
    case os:find_executable("python3") of
        false -> ok;                                                   %% no python: nothing to run
        _ ->
            ?assertMatch([#{status := connected, tools := 2}], [S || #{name := <<"fakeio">>} = S <- tools_mcp:servers()]),
            ?assertEqual({ok, <<"stdio lookup: seal">>}, agent_tools:execute_tool(mcp__fakeio__lookup, #{<<"q">> => <<"seal">>})),
            %% the server adds a tool and says so: it is listed again
            ?assertEqual(not_found, tools_mcp:info(mcp__fakeio__gauge)),
            {ok, _} = agent_tools:execute_tool(mcp__fakeio__lookup, #{<<"q">> => <<"grow">>}),
            wait(fun() -> tools_mcp:info(mcp__fakeio__gauge) =/= not_found end, 100),
            ?assertMatch({ok, #{read_only := true}}, tools_mcp:info(mcp__fakeio__gauge)),
            ?assertMatch([#{tools := 3}], [S || #{name := <<"fakeio">>} = S <- tools_mcp:servers()]),
            %% closing the transport ends the server process
            {ok, St} = beamai_mcp_transport_stdio:connect(#{command => os:find_executable("python3"),
                                                           args => [filename:join(filename:dirname(?FILE), "fake_mcp_stdio.py")]}),
            {os_pid, OsPid} = erlang:port_info(element(2, St), os_pid),
            ok = beamai_mcp_transport_stdio:close(St),
            timer:sleep(200),
            ?assertEqual("", string:trim(os:cmd("ps -o pid= -p " ++ integer_to_list(OsPid))))
    end.

%% A server's own limit for a call (a build takes minutes), else the node's.
timeout_per_server() ->
    [SseTool | _] = [N || #{name := N, server := <<"fakesse">>} <- tools_mcp:tools()],
    [HttpTool | _] = [N || #{name := N, server := <<"fake">>} <- tools_mcp:tools()],
    ?assertEqual(300000, tools_mcp:timeout(SseTool)),
    ?assertEqual(60000, tools_mcp:timeout(HttpTool)),
    ?assertEqual(60000, tools_mcp:timeout(<<"mcp__nosuch__tool">>)).

%% A server for one request, from an operator's template: started with
%% checked parameters, its tools usable, then stopped and gone.
task_servers() ->
    case os:find_executable("python3") of
        false -> ok;
        Py ->
            Script = filename:join(filename:dirname(?FILE), "fake_mcp_stdio.py"),
            os:putenv("EAGENT_TASK_TOOLS", binary_to_list(iolist_to_binary(json:encode(
                #{<<"fakeio">> => #{<<"command">> => list_to_binary(Py),
                                    <<"args">> => [list_to_binary(Script), <<"{card}">>],
                                    <<"tool_timeout_ms">> => 120000,
                                    <<"params">> => #{<<"card">> => <<"^t_[0-9a-f]+$">>}}})))),
            ?assertMatch(#{<<"fakeio">> := _}, tools_mcp:task_templates()),
            %% parameters checked: wrong form, missing, extra, ".."
            ?assertMatch({error, {bad_task_params, _}}, tools_mcp:start_task(<<"fakeio">>, #{<<"card">> => <<"rm -rf /">>})),
            ?assertMatch({error, {bad_task_params, _}}, tools_mcp:start_task(<<"fakeio">>, #{})),
            ?assertMatch({error, {bad_task_params, _}},
                         tools_mcp:start_task(<<"fakeio">>, #{<<"card">> => <<"t_1">>, <<"x">> => <<"y">>})),
            ?assertMatch({error, {unknown_task_template, _}}, tools_mcp:start_task(<<"nope">>, #{})),
            {ok, Name, Tools} = tools_mcp:start_task(<<"fakeio">>, #{<<"card">> => <<"t_1a">>}),
            ?assertEqual(<<"t1_fakeio">>, Name),
            ?assert(lists:member(<<"mcp__t1_fakeio__lookup">>, Tools)),
            ?assertEqual({ok, <<"stdio lookup: seal">>},
                         agent_tools:execute_tool(mcp__t1_fakeio__lookup, #{<<"q">> => <<"seal">>})),
            ?assertEqual(120000, tools_mcp:timeout(<<"mcp__t1_fakeio__lookup">>)),
            %% four at once, not five
            Others = [element(2, tools_mcp:start_task(<<"fakeio">>, #{<<"card">> => <<"t_2b">>})) || _ <- [1, 2, 3]],
            ?assertEqual({error, no_free_task_slot}, tools_mcp:start_task(<<"fakeio">>, #{<<"card">> => <<"t_3c">>})),
            [ok = tools_mcp:stop_task(N) || N <- [Name | Others]],
            ?assertEqual(not_found, tools_mcp:info(mcp__t1_fakeio__lookup)),
            ?assertEqual([], [S || #{name := <<"t", _/binary>>} = S <- tools_mcp:servers()]),
            ?assertEqual({error, not_a_task_server}, tools_mcp:stop_task(<<"fake">>)),
            %% a slot is free again
            {ok, Again, _} = tools_mcp:start_task(<<"fakeio">>, #{<<"card">> => <<"t_4d">>}),
            ok = tools_mcp:stop_task(Again),
            os:unsetenv("EAGENT_TASK_TOOLS")
    end.

%% -- helpers -------------------------------------------------------------------

calls() -> lists:sort([T || {call, T} <- ets:tab2list(?CALLS)]).

wait(_, 0) -> ok;
wait(F, N) -> case F() of true -> ok; false -> receive after 50 -> wait(F, N - 1) end end.

start(M) ->
    case whereis(M) of undefined -> ok; Old -> catch gen_server:stop(Old) end,
    {ok, Pid} = case M of
        agent_tools -> agent_tools:start_link(#{});
        _ -> M:start_link()
    end,
    unlink(Pid),
    Pid.

%% SSE: the stream announces where to POST, then carries every reply.
init(Req0, sse) ->
    catch unregister(tools_mcp_test_sse),
    register(tools_mcp_test_sse, self()),
    Req = cowboy_req:stream_reply(200, #{<<"content-type">> => <<"text/event-stream">>}, Req0),
    cowboy_req:stream_body(<<"event: endpoint\ndata: /messages\n\n">>, nofin, Req),
    {cowboy_loop, Req, sse};
init(Req0, State) when element(1, State) =:= undefined; State =:= [] ->
    case cowboy_req:path(Req0) of
        <<"/messages">> -> sse_post(Req0, State);
        _ -> http_post(Req0, State)
    end.

info({reply, Json}, Req, sse) ->
    cowboy_req:stream_body(<<"event: message\ndata: ", Json/binary, "\n\n">>, nofin, Req),
    {ok, Req, sse};
info(_Msg, Req, State) ->
    {ok, Req, State}.

%% SSE POST: 202 now, the reply on the stream.
sse_post(Req0, State) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    case json:decode(Body) of
        #{<<"id">> := Id, <<"method">> := Method} = M ->
            Result = result(Method, maps:get(<<"params">>, M, #{})),
            tools_mcp_test_sse ! {reply, iolist_to_binary(json:encode(#{<<"jsonrpc">> => <<"2.0">>,
                                                                        <<"id">> => Id, <<"result">> => Result}))};
        _ -> ok
    end,
    {ok, cowboy_req:reply(202, #{}, <<>>, Req1), State}.

%% The fake MCP server: initialize, tools/list, tools/call; notifications get 202.
http_post(Req0, State) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    Msg = json:decode(Body),
    Req = case Msg of
        #{<<"id">> := Id, <<"method">> := <<"tools/call">> = Method} = M ->
            %% as the MCP reference server does: an SSE reply stream that opens
            %% with an id-only priming event (empty data), then the reply
            Result = result(Method, maps:get(<<"params">>, M, #{})),
            Json = iolist_to_binary(json:encode(#{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id, <<"result">> => Result})),
            cowboy_req:reply(200, #{<<"content-type">> => <<"text/event-stream">>, <<"mcp-session-id">> => <<"s1">>},
                             <<"id: prime-1\ndata: \n\nevent: message\nid: m-1\ndata: ", Json/binary, "\n\n">>, Req1);
        #{<<"id">> := Id, <<"method">> := Method} = M ->
            Result = result(Method, maps:get(<<"params">>, M, #{})),
            cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>,
                                    <<"mcp-session-id">> => <<"s1">>},
                             json:encode(#{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id, <<"result">> => Result}), Req1);
        _ ->
            cowboy_req:reply(202, #{}, <<>>, Req1)
    end,
    {ok, Req, State}.

result(<<"initialize">>, _) ->
    #{<<"protocolVersion">> => <<"2025-11-25">>, <<"capabilities">> => #{<<"tools">> => #{}},
      <<"serverInfo">> => #{<<"name">> => <<"fake">>, <<"version">> => <<"1">>}};
result(<<"tools/list">>, _) ->
    Obj = #{<<"type">> => <<"object">>},
    #{<<"tools">> => [#{<<"name">> => <<"lookup">>, <<"description">> => <<"Look something up">>,
                        <<"inputSchema">> => Obj, <<"annotations">> => #{<<"readOnlyHint">> => true}},
                      #{<<"name">> => <<"set_speed">>, <<"description">> => <<"Set the pump speed">>,
                        <<"inputSchema">> => Obj}]};
result(<<"tools/call">>, #{<<"name">> := Name, <<"arguments">> := Args}) ->
    ets:insert(?CALLS, {call, Name}),
    Arg = case maps:values(Args) of [V | _] -> iolist_to_binary(io_lib:format("~p", [V])); [] -> <<>> end,
    Text = case Name of <<"lookup">> -> <<"lookup: ", (maps:get(<<"q">>, Args, <<>>))/binary>>;
                        _ -> <<Name/binary, ": ", Arg/binary>> end,
    #{<<"content">> => [#{<<"type">> => <<"text">>, <<"text">> => Text}]};
result(_, _) ->
    #{}.
