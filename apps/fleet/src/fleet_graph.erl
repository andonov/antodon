%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% fleet_graph.erl — the system's assets and who may talk to whom
%% (docs/design/ese-system-protection.md, step 4), pure. The owner writes it
%% (/etc/antodon/fleet/graph.json), or saves the one suggest/1 proposes from
%% what the hosts saw:
%%
%%   {"assets":  [{"name": "web1", "addresses": ["10.0.1.11"], "tier": "web"},
%%                {"name": "db1",  "addresses": ["10.0.2.5"], "tier": "db", "critical": true},
%%                {"name": "db1",  "addresses": ["10.0.2.0/28"], "tier": "db"}],
%%    "depends": [{"from": "web", "to": "db", "ports": [5432]},
%%                {"from": "admin", "to": "*", "ports": [22]}]}
%%
%% A dependency's from and to are an asset's name, a tier, or "*"; without
%% ports, any port. The fleet's members are assets of the same name.
%%
%% What it is used for (fleet_ctl):
%%   lateral movement  check/2: a connection between two assets the graph
%%                     does not allow (an internal login, a new outbound
%%                     connection: detect_flows on each host) is a finding
%%   blast radius      dependents/2: the fleet never blocks by itself an
%%                     address of an asset others depend on; the owner decides
-module(fleet_graph).

-export([parse/1, asset_of/2, allowed/4, dependents/2, check/2, suggest/2, allowed_any_dep/3]).

%% -> {ok, Graph} | {error, Why}
-spec parse(map()) -> {ok, map()} | {error, binary()}.
parse(#{<<"assets">> := As} = M) when is_list(As) ->
    try
        Assets = [asset(A) || A <- As],
        Names = [N || #{name := N} <- Assets],
        length(lists:usort(Names)) =:= length(Names) orelse throw(<<"two assets of the same name">>),
        Tiers = lists:usort([T || #{tier := T} <- Assets, T =/= null]),
        Deps = [dep(D, Names, Tiers) || D <- maps:get(<<"depends">>, M, [])],
        {ok, #{assets => Assets, depends => Deps}}
    catch throw:Why -> {error, Why}
    end;
parse(_) -> {error, <<"a graph has assets: [{name, addresses, tier}]">>}.

asset(#{<<"name">> := N, <<"addresses">> := Addrs} = A) when is_binary(N), is_list(Addrs), Addrs =/= [] ->
    #{name => N, tier => maps:get(<<"tier">>, A, null), addresses => Addrs, nets => [net(X) || X <- Addrs],
      %% a critical asset gets an owner agent on the controller (fleet_owner)
      critical => maps:get(<<"critical">>, A, false) =:= true};
asset(A) -> throw(iolist_to_binary(["an asset needs a name and addresses: ", json:encode(A)])).

net(X) when is_binary(X) ->
    {Ip, Len0} = case binary:split(X, <<"/">>) of
        [I, L] -> {I, binary_to_integer(L)};
        [I] -> {I, undefined}
    end,
    case inet:parse_address(binary_to_list(Ip)) of
        {ok, T} -> {T, case Len0 of undefined -> tuple_size(T) * case tuple_size(T) of 4 -> 8; 8 -> 16 end; _ -> Len0 end};
        _ -> throw(<<"not an address: ", X/binary>>)
    end;
net(X) -> throw(iolist_to_binary(["not an address: ", json:encode(X)])).

dep(#{<<"from">> := F, <<"to">> := T} = D, Names, Tiers) ->
    [lists:member(X, [<<"*">> | Names ++ Tiers]) orelse throw(<<"a dependency names no asset nor tier: ", X/binary>>) || X <- [F, T]],
    Ports = maps:get(<<"ports">>, D, any),
    (Ports =:= any orelse (is_list(Ports) andalso lists:all(fun is_integer/1, Ports)))
        orelse throw(<<"ports are a list of numbers">>),
    #{from => F, to => T, ports => Ports};
dep(_, _, _) -> throw(<<"a dependency has from and to">>).

%% The asset an address belongs to, or undefined.
-spec asset_of(binary(), map()) -> binary() | undefined.
asset_of(Ip, #{assets := As}) ->
    case inet:parse_address(binary_to_list(Ip)) of
        {ok, T} ->
            case [N || #{name := N, nets := Ns} <- As, lists:any(fun(R) -> detect_proxies:in_range(T, R) end, Ns)] of
                [N | _] -> N;
                [] -> undefined
            end;
        _ -> undefined
    end.

%% May asset From connect to asset To on Port?
-spec allowed(binary(), binary(), integer() | null, map()) -> boolean().
allowed(Same, Same, _, _) -> true;
allowed(From, To, Port, #{depends := Ds} = G) ->
    lists:any(fun(#{from := F, to := T, ports := Ps}) ->
                  is(From, F, G) andalso is(To, T, G) andalso (Ps =:= any orelse lists:member(Port, Ps))
              end, Ds).

is(_, <<"*">>, _) -> true;
is(Name, Name, _) -> true;
is(Name, Tier, #{assets := As}) -> lists:any(fun(#{name := N, tier := T}) -> N =:= Name andalso T =:= Tier end, As).

%% Does From depend on To (a dependency from it to it, not "*" access)?
-spec allowed_any_dep(binary(), binary(), map()) -> boolean().
allowed_any_dep(From, To, G) -> allowed_any(From, To, G).

%% The assets allowed to connect to Name: what blocking or holding it cuts.
-spec dependents(binary(), map()) -> [binary()].
dependents(Name, #{assets := As} = G) ->
    [N || #{name := N} <- As, N =/= Name, allowed_any(N, Name, G)].

allowed_any(From, To, #{depends := Ds} = G) ->
    %% "*" is access (an admin's SSH to anything), not a dependency
    lists:any(fun(#{from := F, to := T}) -> F =/= <<"*">> andalso T =/= <<"*">> andalso is(From, F, G) andalso is(To, T, G) end, Ds).

%% The hosts' flows against the graph. Flows: [{Host, #{dir, peer, port, ...}}]
%% (Host: the reporting member, an asset). -> #{unexpected => [Flow'],
%% unmapped => [Flow']}, Flow' = #{from, to, port, host, flow}: a flow between
%% two assets the graph does not allow; a flow with an internal address that
%% is no asset (unmapped: the graph is incomplete, or a stranger).
-spec check([{binary(), map()}], map()) -> map().
check(Flows, G) ->
    Fs = [edge(H, F, G) || {H, F} <- Flows],
    #{unexpected => [E || #{from := Fr, to := To, port := P} = E <- Fs, Fr =/= undefined, To =/= undefined,
                          not allowed(Fr, To, P, G)],
      unmapped => [E || #{from := Fr, to := To} = E <- Fs, Fr =:= undefined orelse To =:= undefined]}.

edge(H, #{dir := in, peer := P, port := Port} = F, G) ->
    #{from => asset_of(P, G), to => H, port => Port, host => H, flow => F, peer => P};
edge(H, #{dir := out, peer := P, port := Port} = F, G) ->
    #{from => H, to => asset_of(P, G), port => Port, host => H, flow => F, peer => P}.

%% A graph's dependencies from what was seen (the owner reviews it, gives the
%% assets their tiers and saves it): one per (from, to) between assets, with
%% the ports seen; flows with addresses that are no asset are left out.
-spec suggest([{binary(), map()}], map()) -> [map()].
suggest(Flows, G) ->
    Es = [{Fr, To, P} || {H, F} <- Flows, #{from := Fr, to := To, port := P} <- [edge(H, F, G)],
                         Fr =/= undefined, To =/= undefined, Fr =/= To],
    Groups = maps:groups_from_list(fun({Fr, To, _}) -> {Fr, To} end, fun({_, _, P}) -> P end, Es),
    [#{from => Fr, to => To, ports => lists:usort(Ps)} || {{Fr, To}, Ps} <- lists:sort(maps:to_list(Groups))].
