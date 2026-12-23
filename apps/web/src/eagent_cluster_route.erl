%% eagent_cluster_route.erl — Cowboy middleware (after eagent_api_v1, before
%% nova_auth): a request for an instance that lives on another node of the
%% cluster is forwarded there, and a new instance is created on the node
%% eagent_cluster picks (or the one asked for: PUT ...?node=eagent@host).
%%
%%   /api/profiles/:id[/...]        the instance, its chat, jobs, feedback ...
%%   /api/devices/:id/metrics       its device's readings
%%   /api/knowledge/vector/...      its documents: a domain lives with the
%%                                  instance it is named after (the domain in
%%                                  the path, or in an ingest, index or search
%%                                  body, which is then kept for the handler:
%%                                  read_body/1)
%%   /api/eagents/monitor/:id/check, /api/eagents/runs?instance=:id
%%   /api/eagents/alerts/:id/ack, /api/eagents/approvals/:id/approve|reject
%%                                  to the node that holds that alert or request
%%
%% Forwarded as it came (method, path, query, body, Authorization), so the
%% home node authenticates it: the nodes of a cluster share their tokens.
%% A forwarded request carries x-eagent-forwarded and is never forwarded
%% again. The answer says which node gave it (x-eagent-node).
-module(eagent_cluster_route).
-behaviour(cowboy_middleware).
-export([execute/2, target/2, read_body/1]).

-include_lib("kernel/include/logger.hrl").

-define(MAX_BODY, 16 * 1024 * 1024).
-define(FORWARDED_HEADERS, [<<"authorization">>, <<"cookie">>, <<"a2a-version">>, <<"a2a-extensions">>, <<"accept">>,
                            <<"origin">>]).
-define(TIMEOUT_MS, 1800000).            %% a held-open chat may take 25 minutes

execute(Req, Env) ->
    case eagent_cluster:enabled() andalso cowboy_req:header(<<"x-eagent-forwarded">>, Req) =:= undefined of
        false -> {ok, Req, Env};
        true ->
            {Where, Req1} = case body_domain(Req) of
                {yes, Body, R} -> {{domain_home(Body, R), Body}, R};
                no -> {{target(cowboy_req:method(Req), Req), undefined}, Req}
            end,
            route(Where, Req1, Env)
    end.

route({Target, Body}, Req, Env) ->
    case Target of
                {remote, Node, Url} -> forward(Node, Url, Req, created(Req), Body);
                {down, Node} ->
                    {stop, reply(503, #{error => <<"the instance's node is not reachable now">>, node => Node},
                                 cowboy_req:set_resp_header(<<"retry-after">>, <<"30">>, Req))};
                {error, unknown_node} ->
                    {stop, reply(400, #{error => <<"no such node in the cluster (?node=)">>}, Req)};
                _ when Body =/= undefined -> {ok, Req#{eagent_body => Body}, Env};
                _ -> {ok, Req, Env}
    end.

%% The request's body: the one this middleware already read, else read now.
-spec read_body(cowboy_req:req()) -> {ok, binary(), cowboy_req:req()}.
read_body(#{eagent_body := Body} = Req) -> {ok, Body, maps:remove(eagent_body, Req)};
read_body(Req) -> cowboy_req:read_body(Req).

%% An ingest, index or search names its domain in its body (or query).
body_domain(Req) ->
    case {cowboy_req:method(Req), binary:split(cowboy_req:path(Req), <<"/">>, [global, trim_all])} of
        {<<"POST">>, [<<"api">>, <<"knowledge">>, <<"vector">>, A]}
          when A =:= <<"ingest">>; A =:= <<"index">>; A =:= <<"search">> ->
            {Body, Req1} = read_all(Req, <<>>),
            {yes, Body, Req1};
        _ -> no
    end.

domain_home(Body, Req) ->
    D = case catch jsx:decode(Body, [return_maps]) of
        #{<<"domain">> := X} when is_binary(X) -> X;
        _ -> proplists:get_value(<<"domain">>, cowboy_req:parse_qs(Req))
    end,
    domain(D).

%% A knowledge domain lives with the instance it is named after (by default
%% an instance's documents are its own domain); other domains stay here.
domain(D) when is_binary(D), D =/= <<>> ->
    case eagent_cluster:home(D) of
        {remote, _, _} = R -> R;
        {down, _} = Down -> Down;
        _ -> local
    end;
domain(_) -> local.

%% Which node holds an alert or an owner's request: here, or a peer.
holder(alerts, Id) ->
    Has = fun(L) -> is_list(L) andalso lists:any(fun(#{id := A}) -> A =:= Id; (_) -> false end, L) end,
    case Has(catch eagent_monitor:alerts(#{status => all})) of
        true -> local;
        false -> peer_with(fun(N) -> Has(erpc_or(N, eagent_monitor, alerts, [#{status => all}])) end)
    end;
holder(approvals, Id) ->
    Has = fun({ok, _}) -> true; (_) -> false end,
    case Has(catch eagent_approvals:get(Id)) of
        true -> local;
        false -> peer_with(fun(N) -> Has(erpc_or(N, eagent_approvals, get, [Id])) end)
    end.

peer_with(Has) ->
    case [N || N <- eagent_cluster:peer_nodes(), Has(N)] of
        [N | _] -> case eagent_cluster:node_url(N) of undefined -> local; U -> {remote, N, U} end;
        [] -> local
    end.

erpc_or(N, M, F, A) -> try erpc:call(N, M, F, A, 5000) catch _:_ -> undefined end.

%% Where this request belongs: local, or {remote, Node, Url}.
target(Method, Req) ->
    case binary:split(cowboy_req:path(Req), <<"/">>, [global, trim_all]) of
        [<<"api">>, <<"profiles">>, Id | Rest] -> instance(Method, Id, Rest, Req);
        [<<"api">>, <<"devices">>, Id, <<"metrics">>] -> instance(Method, Id, [metrics], Req);
        [<<"api">>, <<"knowledge">>, <<"vector">>, D | _]
          when D =/= <<"index">>, D =/= <<"ingest">>, D =/= <<"search">>, D =/= <<"domains">> -> domain(D);
        [<<"api">>, <<"eagents">>, <<"monitor">>, Id, <<"check">>] -> instance(Method, Id, [check], Req);
        [<<"a2a">>, Id | _] -> instance(Method, Id, [a2a], Req);
        [<<"commerce">>, Id | _] -> instance(Method, Id, [commerce], Req);
        [<<"averato-agent">>, <<"v1">>, <<"agents">>, Id | _] -> instance(Method, Id, [averato], Req);
        [<<"api">>, <<"eagents">>, <<"runs">>] ->
            case proplists:get_value(<<"instance">>, cowboy_req:parse_qs(Req)) of
                I when is_binary(I), I =/= <<>> -> instance(Method, I, [runs], Req);
                _ -> local
            end;
        [<<"api">>, <<"eagents">>, K, Id, _Action] when K =:= <<"alerts">>; K =:= <<"approvals">> ->
            holder(binary_to_atom(K), Id);
        _ -> local
    end.

instance(Method, Id, Rest, Req) ->
    case eagent_cluster:home(Id) of
        local -> local;
        {remote, _, _} = R -> R;
        {down, _} = D -> D;
        none when Method =:= <<"PUT">>, Rest =:= [] ->
            %% a new instance: where there is most room, or where asked
            case proplists:get_value(<<"node">>, cowboy_req:parse_qs(Req)) of
                N when is_binary(N), N =/= <<>> -> eagent_cluster:place(N);
                _ -> eagent_cluster:place()
            end;
        none -> local
    end.

%% The instance a PUT creates (to note on its node once it's there), else none.
created(Req) ->
    case {cowboy_req:method(Req), binary:split(cowboy_req:path(Req), <<"/">>, [global, trim_all])} of
        {<<"PUT">>, [<<"api">>, <<"profiles">>, Id]} -> Id;
        _ -> none
    end.

forward(Node, Url, Req0, Created, Read) ->
    {Body, Req} = case Read of undefined -> read_all(Req0, <<>>); _ -> {Read, Req0} end,
    Qs = cowboy_req:qs(Req),
    Target = binary_to_list(<<Url/binary, (cowboy_req:path(Req))/binary,
                              (case Qs of <<>> -> <<>>; _ -> <<"?", Qs/binary>> end)/binary>>),
    %% what the home node needs to answer as this one would: the credentials,
    %% A2A's service parameters, and the address the client used
    Hs = [{binary_to_list(K), binary_to_list(V)} || {K, V} <- maps:to_list(cowboy_req:headers(Req)),
                                                     lists:member(K, ?FORWARDED_HEADERS)]
         ++ [{"x-eagent-forwarded", atom_to_list(node())},
             {"x-forwarded-host", binary_to_list(host_port(Req))},
             {"x-forwarded-proto", binary_to_list(cowboy_req:scheme(Req))}],
    Method = list_to_atom(string:lowercase(binary_to_list(cowboy_req:method(Req)))),
    CT = binary_to_list(cowboy_req:header(<<"content-type">>, Req, <<"application/json">>)),
    HttpReq = case lists:member(Method, [post, put, patch]) of
        true -> {Target, Hs, CT, Body};
        false -> {Target, Hs}
    end,
    case httpc:request(Method, HttpReq, [{timeout, ?TIMEOUT_MS}, {connect_timeout, 5000}, {autoredirect, false}],
                       [{body_format, binary}]) of
        {ok, {{_, Code, _}, RHs, RBody}} ->
            Code < 300 andalso Created =/= none andalso eagent_cluster:note_instance(Node, Created),
            Keep = maps:from_list([{list_to_binary(K), list_to_binary(V)} || {K, V} <- RHs,
                                   lists:member(K, ["content-type", "deprecation", "retry-after", "location",
                                                    "access-control-allow-origin", "access-control-allow-methods",
                                                    "access-control-allow-headers", "vary"])]),
            {stop, cowboy_req:reply(Code, Keep#{<<"x-eagent-node">> => atom_to_binary(Node)}, RBody, Req)};
        {error, Why} ->
            ?LOG_WARNING("[CLUSTER] forwarding to ~s failed: ~0p", [Node, Why]),
            {stop, reply(502, #{error => <<"the instance's node did not answer">>, node => Node}, Req)}
    end.

read_all(Req0, Acc) ->
    case cowboy_req:has_body(Req0) of
        false -> {Acc, Req0};
        true ->
            case cowboy_req:read_body(Req0, #{length => ?MAX_BODY}) of
                {ok, B, Req} -> {<<Acc/binary, B/binary>>, Req};
                {more, B, Req} -> read_all(Req, <<Acc/binary, B/binary>>)
            end
    end.

reply(Code, Body, Req) ->
    cowboy_req:reply(Code, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req).

host_port(Req) ->
    H = cowboy_req:host(Req), P = cowboy_req:port(Req), S = cowboy_req:scheme(Req),
    case (S =:= <<"http">> andalso P =:= 80) orelse (S =:= <<"https">> andalso P =:= 443) of
        true -> H;
        false -> <<H/binary, ":", (integer_to_binary(P))/binary>>
    end.
