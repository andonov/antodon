%% eagent_monitor_handler.erl
%%
%% GET  /api/eagents/alerts?status=open|all&instance=<id>   alerts, newest first
%% POST /api/eagents/alerts/:id/ack  {"by"?: "..."}         a person has seen it
%% GET  /api/eagents/monitor?instance=<id>                  last check per instance
%% POST /api/eagents/monitor/:id/check                      check that instance now
%% (eagent_monitor; the dashboard shows the same.)
%% GET  /api/eagents/approvals?status=pending|all&instance=<id>  what waits for owners
%% POST /api/eagents/approvals/:id/approve  {"by"?, "note"?}       an approved write runs now
%% POST /api/eagents/approvals/:id/reject   {"by"?, "note"?}
%% (eagent_approvals.)
%% GET  /api/eagents/runs?instance=<id>&limit=<n>  recent runs with their phase
%%                              traces (the dashboard's "inside a request")
%%                              set one up, take it away, play a step
%% GET  /api/eagents/map        instances, their health and owners, and who
%%                              depends on / consults whom (eagent_owners)
%% GET  /api/eagents/tools      MCP servers (state, error) and the tools they give
%% POST /api/eagents/tools      reconnect and re-list now
%% (tools_mcp; an instance uses them through its profile's "mcp_tools".)
-module(eagent_monitor_handler).
-export([init/2]).

-define(MAX_BODY, 16 * 1024).

init(Req0, State) ->
    Req = handle(cowboy_req:method(Req0), cowboy_req:binding(what, Req0),
                 cowboy_req:binding(id, Req0), cowboy_req:binding(action, Req0), Req0),
    {ok, Req, State}.

handle(<<"GET">>, <<"alerts">>, undefined, undefined, Req) ->
    Qs = cowboy_req:parse_qs(Req),
    Status = case proplists:get_value(<<"status">>, Qs, <<"open">>) of <<"all">> -> all; _ -> open end,
    reply(200, #{alerts => cluster_list(eagent_monitor, alerts, with_instance(Req, Qs, #{status => Status}), opened_at)}, Req);
handle(<<"POST">>, <<"alerts">>, Id, <<"ack">>, Req0) ->
    case team_may(Req0, fun() -> [I || #{id := A, instance := I} <- eagent_monitor:alerts(#{status => all}), A =:= Id] end) of
        false -> reply(403, #{error => <<"not one of your team's alerts">>}, Req0);
        true -> ack(Id, Req0)
    end;
handle(<<"POST">>, <<"approvals">>, Id, Action, Req0) when Action =:= <<"approve">>; Action =:= <<"reject">> ->
    %% a team's URL proposals are the operator's to decide
    case team_may(Req0, fun() -> case eagent_approvals:get(Id) of
                                     {ok, #{instance := I, kind := K}} when K =/= <<"api_url">> -> [I];
                                     _ -> []
                                 end end) of
        false -> reply(403, #{error => <<"not one of your team's requests">>}, Req0);
        true -> decide(Id, Action, Req0)
    end;
handle(<<"GET">>, <<"monitor">>, undefined, undefined, Req) ->
    Qs = cowboy_req:parse_qs(Req),
    Scope = maps:get(instance, with_instance(Req, Qs, #{}), all),
    Arg = case Scope of I when is_binary(I) -> I; _ -> all end,
    %% every node's instances: each node monitors its own
    St = lists:foldl(fun({_, M}, Acc) when is_map(M) -> maps:merge(M, Acc); (_, Acc) -> Acc end,
                     eagent_monitor:status(Arg), eagent_cluster:on_peers(eagent_monitor, status, [Arg])),
    reply(200, #{instances => [S#{id => Id} || {Id, S} <- maps:to_list(St), eagent_scope:match(Scope, Id)]}, Req);
handle(<<"POST">>, <<"monitor">>, Id, <<"check">>, Req) ->
    case eagent_monitor:check_now(Id) of
        {ok, Results} -> reply(200, #{id => Id, results => Results}, Req);
        {error, not_found} -> reply(404, #{error => <<"unknown profile">>}, Req)
    end;
handle(<<"GET">>, <<"approvals">>, undefined, undefined, Req) ->
    Qs = cowboy_req:parse_qs(Req),
    Status = case proplists:get_value(<<"status">>, Qs, <<"pending">>) of <<"all">> -> all; _ -> pending end,
    reply(200, #{approvals => cluster_list(eagent_approvals, list, with_instance(Req, Qs, #{status => Status}), requested_at)}, Req);
handle(<<"GET">>, <<"map">>, undefined, undefined, Req) ->
    #{nodes := Ns, edges := Es} = M = eagent_owners:map(),
    %% a client token sees only its own instances (nova_auth)
    case nova_auth:client(Req) of
        undefined -> reply(200, M, Req);
        #{prefix := Pre} ->
            Mine = fun(I) -> byte_size(I) > byte_size(Pre) andalso binary:part(I, 0, byte_size(Pre)) =:= Pre end,
            reply(200, #{nodes => [N || #{id := I} = N <- Ns, Mine(I)],
                         edges => [E || #{from := F, to := T} = E <- Es, Mine(F), Mine(T)]}, Req)
    end;
handle(<<"GET">>, <<"runs">>, undefined, undefined, Req) ->
    Qs = cowboy_req:parse_qs(Req),
    Limit = try binary_to_integer(proplists:get_value(<<"limit">>, Qs, <<"50">>)) of
        N when N >= 1, N =< 300 -> N;
        _ -> 50
    catch _:_ -> 50 end,
    reply(200, #{runs => eagent_stats:recent_runs(with_instance(Req, Qs, #{limit => Limit}))}, Req);
handle(<<"GET">>, <<"tools">>, undefined, undefined, Req) ->
    {Servers, Tools} = case erlang:function_exported(tools_mcp, servers, 0) of
        true  -> {[maps:remove(pid, S) || S <- tools_mcp:servers()], tools_mcp:tools()};
        false -> {[], []}
    end,
    reply(200, #{servers => Servers, tools => Tools}, Req);
handle(<<"POST">>, <<"tools">>, undefined, undefined, Req) ->
    case erlang:function_exported(tools_mcp, refresh, 0) of
        true  -> ok = tools_mcp:refresh(), reply(202, #{status => <<"reconnecting">>}, Req);
        false -> reply(503, #{error => <<"the tools app is not running">>}, Req)
    end;
handle(_, _, _, _, Req) ->
    reply(405, #{error => <<"method not allowed">>}, Req).

ack(Id, Req0) ->
    {By, Req1} = case cowboy_req:read_body(Req0, #{length => ?MAX_BODY}) of
        {ok, Body, R} ->
            case catch jsx:decode(Body, [return_maps]) of
                #{<<"by">> := B} when is_binary(B) -> {B, R};
                _ -> {null, R}
            end;
        {more, _, R} -> {null, R}
    end,
    case eagent_monitor:ack(Id, decider(Req1, By)) of
        {ok, A} -> reply(200, #{alert => A}, Req1);
        {error, not_found} -> reply(404, #{error => <<"unknown alert">>}, Req1)
    end.

decide(Id, Action, Req0) ->
    {In, Req1} = case cowboy_req:read_body(Req0, #{length => ?MAX_BODY}) of
        {ok, Body, R} ->
            case catch jsx:decode(Body, [return_maps]) of
                M when is_map(M) -> {M, R};
                _ -> {#{}, R}
            end;
        {more, _, R} -> {#{}, R}
    end,
    Text = fun(K) -> case maps:get(K, In, null) of B when is_binary(B), byte_size(B) =< 500 -> B; _ -> null end end,
    Decision = case Action of <<"approve">> -> approve; <<"reject">> -> reject end,
    case eagent_approvals:decide(Id, Decision, decider(Req1, Text(<<"by">>)), Text(<<"note">>)) of
        {ok, A} -> reply(200, #{approval => A}, Req1);
        {error, not_found} -> reply(404, #{error => <<"unknown request">>}, Req1);
        {error, {not_pending, St}} -> reply(409, #{error => <<"already decided">>, status => St}, Req1)
    end.

%% A team's person may act only on its team's instances; the operator and
%% operator-level people on any.
team_may(Req, Instances) ->
    case nova_auth:client(Req) of
        #{prefix := P} -> lists:any(fun(I) -> eagent_scope:match({prefix, P}, I) end, Instances());
        undefined -> true
    end.

%% who decided: the person behind the token, else the name given
decider(Req, Given) ->
    case nova_auth:person(Req) of
        undefined -> Given;
        Name -> Name
    end.

%% one instance (?instance=), else a client team's own (its dashboard)
with_instance(Req, Qs, Opts) ->
    case {proplists:get_value(<<"instance">>, Qs), nova_auth:client(Req)} of
        {I, _} when is_binary(I), I =/= <<>> -> Opts#{instance => I};
        {_, #{prefix := P}} -> Opts#{instance => {prefix, P}};
        _ -> Opts
    end.

%% A list as the whole cluster has it: this node's and every live peer's
%% (each node keeps its own instances' alerts and approvals), newest first.
cluster_list(M, F, Filter, Key) ->
    Peers = lists:append([L || {_, L} <- eagent_cluster:on_peers(M, F, [Filter]), is_list(L)]),
    lists:sort(fun(A, B) -> maps:get(Key, A, 0) >= maps:get(Key, B, 0) end, M:F(Filter) ++ Peers).

reply(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>,
                               <<"cache-control">> => <<"no-store">>}, jsx:encode(Body), Req).
