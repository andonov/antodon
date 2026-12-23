%% tools_mcp.erl
%% Tools from MCP servers for eagent instances.
%%
%% Servers are configured for the node (tools app env `mcp_servers`, plus
%% EAGENT_MCP_SERVERS as JSON): #{name, transport => http, url, headers?}
%% (streamable HTTP), #{name, transport => sse, url, headers?} (the older
%% SSE transport) or #{name, transport => stdio, command, args?}. Each is connected with
%% BeamAI's MCP client (src/beamai/, see NOTICE); its tools are registered
%% with agent_tools as mcp__<server>__<tool>, so an instance's model sees
%% them like any other tool once its profile allows them (`mcp_tools`).
%% Servers that are down are retried every minute; their tools disappear
%% until they are back. A server that announces a changed tool list
%% (notifications/tools/list_changed) is listed again: new tools appear,
%% removed ones disappear.
%%
%% Calls (call/2, from agent_tools:execute_tool/2) run in the caller's
%% process, never in this server or in agent_tools: a slow tool does not
%% hold up others. What a tool may do is read from its MCP annotations:
%%   readOnlyHint true  reads only: runs; replayable by the fast path
%%   anything else      may change things: refused unless the instance's
%%                      profile sets "mcp_writes": true, and then, when the
%%                      instance has an owner, it waits for the owner's
%%                      approval like a device write (eagent_approvals).
%% In local-only mode (the default) an HTTP server must be on a local
%% address (outbound_policy); stdio servers are commands this node runs and
%% exist only if configured.
-module(tools_mcp).

-define(TASK_SLOTS, 4).
-behaviour(gen_server).

-export([start_link/0, servers/0, tools/0, info/1, call/2, call_approved/2, timeout/1,
         start_task/2, stop_task/1, task_templates/0,
         read_only/1, is_mcp/1, expand/1, refresh/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TAB, tools_mcp_tools).            %% {ToolAtom, Info} | {{server, Name}, Status}
-define(RETRY_MS, 60_000).
-define(CONNECT_WAIT_MS, 15_000).
-define(PREFIX, "mcp__").

%% -- API ----------------------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Configured servers and their state.
-spec servers() -> [map()].
servers() ->
    case ets:info(?TAB) of
        undefined -> [];
        _ -> lists:sort([St || {{server, _}, St} <- ets:tab2list(?TAB)])
    end.

%% Every tool currently available, as #{name, server, tool, description,
%% read_only}.
-spec tools() -> [map()].
tools() ->
    case ets:info(?TAB) of
        undefined -> [];
        _ -> lists:sort([I#{name => atom_to_binary(N)} || {N, I} <- ets:tab2list(?TAB), is_atom(N)])
    end.

-spec info(atom() | binary()) -> {ok, map()} | not_found.
info(Name) ->
    case tool_atom(Name) of
        undefined -> not_found;
        A ->
            case catch ets:lookup(?TAB, A) of
                [{_, I}] -> {ok, I};
                _ -> not_found
            end
    end.

%% How long a call of this MCP tool may take (its server's tool_timeout_ms).
-spec timeout(atom() | binary()) -> pos_integer().
timeout(Name) ->
    case info(Name) of
        {ok, #{server := S}} ->
            case catch ets:lookup(?TAB, {server, S}) of
                [{_, #{tool_timeout_ms := Ms}}] -> Ms;
                _ -> default_timeout()
            end;
        _ -> default_timeout()
    end.

-spec is_mcp(atom() | binary()) -> boolean().
is_mcp(Name) ->
    lists:prefix(?PREFIX, to_list(Name)).

%% A tool known to only read (MCP readOnlyHint): safe to replay.
-spec read_only(atom() | binary()) -> boolean().
read_only(Name) ->
    case info(Name) of
        {ok, #{read_only := R}} -> R;
        _ -> false
    end.

%% A profile's `mcp_tools` ("server/*", "server/tool") as registered tool
%% names (binaries). Servers that are down contribute nothing now.
-spec expand([binary()]) -> [binary()].
expand(Patterns) ->
    All = tools(),
    lists:usort(lists:append(
        [case binary:split(P, <<"/">>) of
             [S, <<"*">>] -> [N || #{name := N, server := Sv} <- All, Sv =:= S];
             [S, T]       -> [N || #{name := N, server := Sv, tool := Tl} <- All, Sv =:= S, Tl =:= T];
             _            -> []
         end || P <- Patterns, is_binary(P)])).

%% Run a tool for the calling agent (agent_tools:execute_tool/2).
-spec call(atom() | binary(), map()) -> {ok, binary()} | {error, term()}.
call(Name, Args) ->
    case info(Name) of
        not_found -> {error, {unknown_tool, Name, <<"its MCP server is not connected">>}};
        {ok, #{read_only := true} = I} -> invoke(I, Args);
        {ok, I} -> guarded_write(I, Args)
    end.

%% A changing tool the owner approved (eagent_approvals:decide/4).
-spec call_approved(binary(), map()) -> {ok, binary()} | {error, term()}.
call_approved(Name, Args) ->
    case info(Name) of
        {ok, I} -> invoke(I, Args);
        not_found -> {error, {unknown_tool, Name, <<"its MCP server is not connected">>}}
    end.

%% Reconnect and re-list now (also done every minute for servers that are down).
-spec refresh() -> ok.
refresh() ->
    gen_server:cast(?MODULE, reconnect_all).

%% -- gen_server ---------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),
    ets:new(?TAB, [named_table, set, protected, {read_concurrency, true}]),
    Servers = maps:from_list([{maps:get(name, C), #{config => C, pid => undefined, status => down,
                                                     error => null, tools => []}}
                              || C <- configured()]),
    [publish(N, Srv) || {N, Srv} <- maps:to_list(Servers)],
    self() ! reconnect_all,
    {ok, #{servers => Servers}}.

handle_call({start_task, C}, _From, #{servers := Ss} = S) ->
    Busy = [N || {N, #{task := true}} <- maps:to_list(Ss)],
    Tpl = maps:get(template, C),
    case [N || K <- lists:seq(1, ?TASK_SLOTS),
               N <- [<<"t", (integer_to_binary(K))/binary, "_", Tpl/binary>>], not lists:member(N, Busy)] of
        [] -> {reply, {error, no_free_task_slot}, S};
        [Name | _] ->
            Srv = connect(Name, #{config => C#{name => Name}, pid => undefined, status => down, error => null,
                                  tools => [], task => true}),
            case Srv of
                #{status := connected, tools := Tools} ->
                    publish(Name, Srv),
                    {reply, {ok, Name, Tools}, S#{servers := Ss#{Name => Srv}}};
                #{error := Why} ->
                    {reply, {error, {task_server_failed, Why}}, S}
            end
    end;
handle_call({stop_task, Name}, _From, #{servers := Ss} = S) ->
    case maps:take(Name, Ss) of
        {#{task := true} = Srv, Ss1} ->
            unregister_server_tools(Name, Srv),
            case maps:get(pid, Srv) of
                Pid when is_pid(Pid) -> catch beamai_mcp_client:stop(Pid);
                _ -> ok
            end,
            ets:delete(?TAB, {server, Name}),
            {reply, ok, S#{servers := Ss1}};
        _ -> {reply, {error, not_a_task_server}, S}
    end;
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_request}, S}.

handle_cast(reconnect_all, S) ->
    {noreply, reconnect_all(S)};
handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info(reconnect_all, S) ->
    S1 = reconnect_all(S),
    erlang:send_after(?RETRY_MS, self(), reconnect_all),
    {noreply, S1};
handle_info({mcp_notification, Pid, <<"notifications/tools/list_changed">>, _}, #{servers := Ss} = S) ->
    case [N || {N, #{pid := P, status := connected}} <- maps:to_list(Ss), P =:= Pid] of
        [N] ->
            Srv = relist(N, maps:get(N, Ss)),
            publish(N, Srv),
            {noreply, S#{servers := Ss#{N => Srv}}};
        [] ->
            {noreply, S}
    end;
handle_info({'EXIT', Pid, Reason}, #{servers := Ss} = S) ->
    case [N || {N, #{pid := P}} <- maps:to_list(Ss), P =:= Pid] of
        [N] ->
            logger:warning("[tools_mcp] MCP server ~s disconnected: ~0p", [N, Reason]),
            Srv = down(maps:get(N, Ss), Reason),
            publish(N, Srv),
            {noreply, S#{servers := Ss#{N => Srv}}};
        [] ->
            {noreply, S}
    end;
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, #{servers := Ss}) ->
    [catch beamai_mcp_client:stop(P) || #{pid := P} <- maps:values(Ss), is_pid(P)],
    ok.

code_change(_OldVsn, S, _Extra) -> {ok, S}.

%% -- Connecting ---------------------------------------------------------------

reconnect_all(#{servers := Ss} = S) ->
    S#{servers := maps:map(fun(_N, #{task := true} = Srv) -> Srv;      %% a task's server: never again
                              (N, #{status := down} = Srv) ->
                                   Srv1 = connect(N, Srv),
                                   publish(N, Srv1),
                                   Srv1;
                              (_N, Srv) -> Srv
                           end, Ss)}.

%% What calls and servers/0 read, without asking this process.
publish(N, #{config := C, status := St, error := E, tools := Ts, pid := Pid}) ->
    ets:insert(?TAB, {{server, N}, #{name => N, transport => maps:get(transport, C), target => target(C),
                                     status => St, error => E, tools => length(Ts), pid => Pid,
                                     tool_timeout_ms => maps:get(tool_timeout_ms, C, default_timeout())}}).

connect(Name, #{config := C} = Srv) ->
    case allowed(C) of
        {error, Why} ->
            Srv#{status => down, error => fmt(Why)};
        ok ->
            ClientCfg = maps:with([transport, url, headers, command, args, env], C),
            case catch beamai_mcp_client:start_link(ClientCfg#{
                     client_info => #{<<"name">> => <<"eagent">>, <<"version">> => <<"0.1.0">>},
                     tool_timeout => maps:get(tool_timeout_ms, C, default_timeout()),
                     notify => self()}) of
                {ok, Pid} ->
                    case wait_connected(Pid, ?CONNECT_WAIT_MS) andalso list_all(Pid) of
                        {ok, Tools} ->
                            Registered = register_tools(Name, Tools),
                            logger:notice("[tools_mcp] MCP server ~s connected: ~p tool(s)", [Name, length(Registered)]),
                            Srv#{pid => Pid, status => connected, error => null, tools => Registered};
                        Other ->
                            catch beamai_mcp_client:stop(Pid),
                            flush_exit(Pid),
                            Srv#{pid => undefined, status => down,
                                 error => fmt(case Other of false -> not_connected; _ -> Other end)}
                    end;
                Err ->
                    Srv#{status => down, error => fmt(Err)}
            end
    end.

%% The server's tools again, after it said they changed.
relist(Name, #{pid := Pid, tools := Old} = Srv) ->
    case list_all(Pid) of
        {ok, Tools} ->
            Registered = register_tools(Name, Tools),
            Gone = Old -- Registered,
            [ets:delete(?TAB, binary_to_atom(T)) || T <- Gone],
            [catch agent_tools:unregister_tool(binary_to_atom(T)) || T <- Gone],
            logger:notice("[tools_mcp] MCP server ~s changed its tools: ~p tool(s), ~p new, ~p removed",
                          [Name, length(Registered), length(Registered -- Old), length(Gone)]),
            Srv#{tools => Registered};
        Err ->
            logger:warning("[tools_mcp] MCP server ~s changed its tools, listing them failed: ~0p", [Name, Err]),
            Srv
    end.

down(#{tools := Ts} = Srv, Reason) ->
    [ets:delete(?TAB, binary_to_atom(T)) || T <- Ts],
    [catch agent_tools:unregister_tool(binary_to_atom(T)) || T <- Ts],
    Srv#{pid => undefined, status => down, error => fmt(Reason), tools => []}.

wait_connected(Pid, Left) when Left =< 0 -> catch beamai_mcp_client:get_state(Pid) =:= {ok, connected};
wait_connected(Pid, Left) ->
    case catch beamai_mcp_client:get_state(Pid) of
        {ok, connected} -> true;
        {ok, disconnected} -> false;
        {'EXIT', _} -> false;
        _ -> receive after 100 -> ok end, wait_connected(Pid, Left - 100)
    end.

%% tools/list, following pagination.
list_all(Pid) -> list_all(Pid, undefined, []).
list_all(Pid, Cursor, Acc) ->
    case beamai_mcp_client:list_tools(Pid, Cursor) of
        {ok, #{<<"tools">> := Ts} = R} ->
            case maps:get(<<"nextCursor">>, R, undefined) of
                Next when is_binary(Next), Next =/= <<>> -> list_all(Pid, Next, Acc ++ Ts);
                _ -> {ok, Acc ++ Ts}
            end;
        {ok, Other} -> {error, {unexpected_tools_list, Other}};
        Err -> Err
    end.

%% Register each tool with agent_tools and keep what calls need to know.
register_tools(Server, Tools) ->
    lists:filtermap(fun(#{<<"name">> := Tool} = T) when is_binary(Tool) ->
        case safe_part(Tool) of
            false ->
                logger:warning("[tools_mcp] skipping ~s/~s: name not usable as a tool name", [Server, Tool]),
                false;
            true ->
                Name = <<?PREFIX, Server/binary, "__", Tool/binary>>,
                Atom = binary_to_atom(Name),
                Ann = maps:get(<<"annotations">>, T, #{}),
                ReadOnly = is_map(Ann) andalso maps:get(<<"readOnlyHint">>, Ann, false) =:= true,
                Desc = maps:get(<<"description">>, T, <<>>),
                Schema = #{<<"name">> => Name,
                           <<"description">> => iolist_to_binary([<<"[MCP ">>, Server, <<"] ">>, Desc,
                                                                 case ReadOnly of true -> <<>>;
                                                                     false -> <<" (may change things)">> end]),
                           <<"parameters">> => maps:get(<<"inputSchema">>, T, #{<<"type">> => <<"object">>})},
                ok = agent_tools:register_tool(Atom, Schema),
                ets:insert(?TAB, {Atom, #{server => Server, tool => Tool, read_only => ReadOnly,
                                          description => Desc}}),
                {true, Name}
        end;
       (_) -> false
    end, Tools).

%% -- Task servers ---------------------------------------------------------------
%%
%% A server started for one request (a coding card's tools in its worktree),
%% from a template the operator configured: EAGENT_TASK_TOOLS, a JSON object
%%   {"code": {"command": "sudo", "args": ["-n", "/usr/local/sbin/l2-agent-run",
%%             "mcp", "{user}", "{worktree}"], "tool_timeout_ms": 900000,
%%             "params": {"user": "^builder$", "worktree": "^/home/builder/projects/[a-z0-9._/-]+$"}}}
%% A request names a template and its parameters, never a command; each
%% parameter must match its regular expression, and "{name}" in command and
%% args is replaced by it. At most ?TASK_SLOTS servers of a template run at
%% once, named t<slot>_<template>, so tool names (atoms) do not grow with
%% the number of tasks. A task's server is never reconnected: its request
%% stops it (stop_task/1).

-spec task_templates() -> #{binary() => map()}.
task_templates() ->
    case os:getenv("EAGENT_TASK_TOOLS") of
        false -> #{};
        "" -> #{};
        J ->
            try json:decode(list_to_binary(J)) of
                M when is_map(M) ->
                    maps:filtermap(fun(K, V) -> template(K, V) end, M);
                _ -> #{}
            catch _:_ ->
                logger:warning("[tools_mcp] EAGENT_TASK_TOOLS is not valid JSON"), #{}
            end
    end.

template(K, #{<<"command">> := Cmd} = V) when is_binary(Cmd) ->
    case safe_part(K) andalso byte_size(K) =< 20 of
        true ->
            Params = maps:get(<<"params">>, V, #{}),
            {true, with_timeout(maps:get(<<"tool_timeout_ms">>, V, undefined),
                                #{template => K, transport => stdio, command => binary_to_list(Cmd),
                                  args => [A || A <- maps:get(<<"args">>, V, []), is_binary(A)],
                                  params => maps:filter(fun(PK, PV) -> is_binary(PK) andalso is_binary(PV) end,
                                                        Params)})};
        false -> false
    end;
template(_, _) -> false.

%% Start a template's server with these parameters: its server name and
%% the names of its tools (registered like any MCP tool).
-spec start_task(binary(), #{binary() => binary()}) -> {ok, binary(), [binary()]} | {error, term()}.
start_task(Template, Params) when is_binary(Template), is_map(Params) ->
    case maps:find(Template, task_templates()) of
        error -> {error, {unknown_task_template, Template}};
        {ok, #{params := Rules} = T} ->
            case check_params(Rules, Params) of
                ok ->
                    Fill = fun(S) -> fill(S, Params) end,
                    C = maps:without([params], T#{command => Fill(maps:get(command, T)),
                                                  args => [Fill(binary_to_list(A)) || A <- maps:get(args, T)]}),
                    gen_server:call(?MODULE, {start_task, C}, ?CONNECT_WAIT_MS + 10_000);
                {error, _} = E -> E
            end
    end;
start_task(_, _) -> {error, bad_task}.

-spec stop_task(binary()) -> ok | {error, term()}.
stop_task(Name) ->
    gen_server:call(?MODULE, {stop_task, Name}, 30_000).

%% Every rule's parameter given and matching (the whole value), and nothing else.
check_params(Rules, Params) ->
    Extra = maps:keys(Params) -- maps:keys(Rules),
    Bad = [K || {K, Re} <- maps:to_list(Rules),
                not (is_binary(maps:get(K, Params, undefined))
                     andalso re:run(maps:get(K, Params), Re, [{capture, none}, unicode]) =:= match
                     andalso binary:match(maps:get(K, Params), [<<"..">>, <<"\0">>]) =:= nomatch)],
    case {Extra, Bad} of
        {[], []} -> ok;
        _ -> {error, {bad_task_params, Extra ++ Bad}}
    end.

fill(S, Params) ->
    lists:flatten(maps:fold(fun(K, V, Acc) ->
                                    string:replace(Acc, "{" ++ binary_to_list(K) ++ "}", binary_to_list(V), all)
                            end, S, Params)).

unregister_server_tools(Name, #{tools := Tools}) ->
    [begin
         A = binary_to_existing_atom(T),
         catch agent_tools:unregister_tool(A),
         ets:delete(?TAB, A)
     end || T <- Tools],
    logger:notice("[tools_mcp] task server ~s stopped", [Name]),
    ok.

%% -- Calling ------------------------------------------------------------------

invoke(#{server := Server, tool := Tool}, Args) ->
    case catch ets:lookup(?TAB, {server, Server}) of
        [{_, #{status := connected, pid := Pid} = S}] when is_pid(Pid) ->
            Timeout = maps:get(tool_timeout_ms, S, default_timeout()),
            case catch beamai_mcp_client:call_tool(Pid, Tool, Args, Timeout) of
                {ok, #{<<"isError">> := true} = R} -> {error, {mcp_tool_error, content_text(R)}};
                {ok, #{} = R} -> {ok, content_text(R)};
                {ok, Other} -> {ok, to_text(Other)};
                {error, _} = E -> E;
                Other -> {error, {mcp_call_failed, Other}}
            end;
        _ ->
            {error, {mcp_server_down, Server}}
    end.

%% A changing tool: allowed by the instance's profile? waits for its owner?
guarded_write(#{server := S, tool := T} = I, Args) ->
    Name = <<?PREFIX, S/binary, "__", T/binary>>,
    case caller_instance() of
        undefined ->
            {error, {mcp_write_refused, Name, <<"tools that may change things run only for an instance">>}};
        Inst ->
            case catch device_profiles:get_profile(Inst) of
                {ok, P} ->
                    case maps:get(<<"mcp_writes">>, P, false) of
                        true ->
                            case maps:get(writes, eagent_approvals:policy(P)) of
                                false -> invoke(I, Args);
                                true -> wait_for_owner(Inst, Name, Args)
                            end;
                        false ->
                            {error, {mcp_write_refused, Name,
                                     <<"this tool may change things; the instance's profile does not allow that "
                                       "(\"mcp_writes\": true)">>}}
                    end;
                _ ->
                    {error, {unknown_instance, Inst}}
            end
    end.

wait_for_owner(Inst, Name, Args) ->
    case catch eagent_approvals:request(#{instance => Inst, kind => write,
                                         action => #{<<"mcp_tool">> => Name, <<"args">> => Args},
                                         summary => <<"MCP ", Name/binary>>}) of
        {ok, #{id := Id, owner := Owner}} ->
            Who = case Owner of #{<<"name">> := N} -> N; _ -> <<"the owner">> end,
            {ok, iolist_to_binary(json:encode(#{<<"status">> => <<"waiting_for_owner">>, <<"approval_id">> => Id,
                <<"owner">> => Who,
                <<"message">> => <<"Not done yet: this action waits for ", Who/binary, "'s approval (request ",
                                   Id/binary, "). Tell the user it is pending; do not repeat the call.">>}))};
        Other ->
            {error, {approval_unavailable, Other}}
    end.

%% The instance an agent process acts for (agent_instance sets eagent_agent_id
%% in its tool-call processes; profile agents are "profile-<id>").
caller_instance() ->
    case get(eagent_agent_id) of
        <<"profile-", Inst/binary>> -> Inst;
        _ -> undefined
    end.

%% -- Config -------------------------------------------------------------------

configured() ->
    FromEnv = case os:getenv("EAGENT_MCP_SERVERS") of
        V when is_list(V), V =/= "" ->
            try json:decode(list_to_binary(V)) of
                L when is_list(L) -> L;
                _ -> logger:warning("[tools_mcp] EAGENT_MCP_SERVERS is not a JSON list"), []
            catch _:_ -> logger:warning("[tools_mcp] EAGENT_MCP_SERVERS is not valid JSON"), []
            end;
        _ -> []
    end,
    lists:filtermap(fun normalise/1, application:get_env(tools, mcp_servers, []) ++ FromEnv).

%% A server's own limit for one tool call ("tool_timeout_ms", 1 s to 1 h): a
%% build or a test suite takes minutes, a lookup seconds. Default: the node's
%% tool_timeout_ms (60 s).
with_timeout(Ms, C) when is_integer(Ms), Ms >= 1000, Ms =< 3_600_000 -> C#{tool_timeout_ms => Ms};
with_timeout(_, C) -> C.

default_timeout() -> application:get_env(tools, tool_timeout_ms, 60_000).

normalise(Raw) when is_map(Raw) ->
    G = fun(K) -> case maps:get(K, Raw, undefined) of
                      undefined -> maps:get(atom_to_binary(K), Raw, undefined);
                      V -> V
                  end end,
    Name = to_bin(G(name)),
    Url = G(url),
    Command = G(command),
    case {is_binary(Name) andalso safe_part(Name) andalso byte_size(Name) =< 32, to_bin(G(transport))} of
        {true, T} when (T =:= <<"http">> orelse T =:= <<"sse">>), Url =/= undefined ->
            {true, with_timeout(G(tool_timeout_ms),
                                #{name => Name, transport => binary_to_atom(T), url => to_bin(Url),
                                  headers => [{to_bin(K), to_bin(V)} || {K, V} <- headers(G(headers))]})};
        {true, <<"stdio">>} when Command =/= undefined ->
            {true, with_timeout(G(tool_timeout_ms),
                                #{name => Name, transport => stdio, command => to_list(Command),
                                  args => [to_list(A) || A <- case G(args) of L when is_list(L) -> L; _ -> [] end]})};
        _ ->
            logger:warning("[tools_mcp] ignoring MCP server config ~0p: needs name (a-z 0-9 _) and "
                           "transport http or sse + url, or stdio + command", [Raw]),
            false
    end;
normalise(Raw) ->
    logger:warning("[tools_mcp] ignoring MCP server config ~0p", [Raw]),
    false.

headers(M) when is_map(M) -> maps:to_list(M);
headers(L) when is_list(L) -> [{K, V} || {K, V} <- L];
headers(_) -> [].

%% An HTTP or SSE server must be local in local-only mode.
allowed(#{url := Url}) ->
    case catch outbound_policy:check_url(Url) of
        ok -> ok;
        {error, _} = E -> E;
        Other -> {error, Other}
    end;
allowed(_) ->
    ok.

target(#{url := U}) -> U;
target(#{transport := stdio, command := C}) -> list_to_binary(C).

%% -- Helpers ------------------------------------------------------------------

%% Letters, digits, _ and - only: the part becomes an atom and a tool name.
safe_part(B) when is_binary(B) ->
    re:run(B, <<"^[A-Za-z0-9_-]{1,64}$">>, [{capture, none}]) =:= match;
safe_part(_) -> false.

tool_atom(A) when is_atom(A) -> A;
tool_atom(B) when is_binary(B) ->
    try binary_to_existing_atom(B) catch error:badarg -> undefined end;
tool_atom(_) -> undefined.

%% An MCP tool result's content as text (text parts joined; others noted).
content_text(#{<<"content">> := Parts}) when is_list(Parts) ->
    iolist_to_binary(lists:join(<<"\n">>, [part_text(P) || P <- Parts]));
content_text(R) -> to_text(R).

part_text(#{<<"type">> := <<"text">>, <<"text">> := T}) -> T;
part_text(#{<<"type">> := <<"resource">>, <<"resource">> := #{<<"text">> := T}}) -> T;
part_text(#{<<"type">> := Type}) -> <<"[", Type/binary, " content]">>;
part_text(P) -> to_text(P).

to_text(B) when is_binary(B) -> B;
to_text(T) -> try iolist_to_binary(json:encode(T)) catch _:_ -> fmt(T) end.

flush_exit(Pid) -> receive {'EXIT', Pid, _} -> ok after 0 -> ok end.

to_bin(undefined) -> undefined;
to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).

to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(A) when is_atom(A) -> atom_to_list(A);
to_list(L) when is_list(L) -> L.

fmt(T) -> iolist_to_binary(io_lib:format("~0p", [T])).
