%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% fleet_owner_test.erl — the critical assets' owners: their instances, the
%% signals (a host's findings and drift, unexpected connections, a dependency
%% in an incident), raised once and cleared, judged by the asset's agent; a
%% proposal waits for the owner and, approved, the controller carries it out.
-module(fleet_owner_test).
-include_lib("eunit/include/eunit.hrl").

graph() ->
    #{<<"assets">> => [#{<<"name">> => <<"web1">>, <<"addresses">> => [<<"10.0.1.11">>], <<"tier">> => <<"web">>,
                         <<"critical">> => true},
                       #{<<"name">> => <<"web2">>, <<"addresses">> => [<<"10.0.1.12">>], <<"tier">> => <<"web">>},
                       #{<<"name">> => <<"db1">>, <<"addresses">> => [<<"10.0.2.5">>], <<"tier">> => <<"db">>,
                         <<"critical">> => true}],
      <<"depends">> => [#{<<"from">> => <<"web">>, <<"to">> => <<"db">>, <<"ports">> => [5432]}]}.

report(Findings, Drift) ->
    #{<<"attackers">> => [], <<"blocked">> => [], <<"flows">> => [], <<"posture">> => #{},
      <<"findings">> => Findings, <<"drift">> => Drift}.

signals_test() ->
    {ok, G} = fleet_graph:parse(graph()),
    Rep = #{<<"db1">> => report([#{<<"key">> => <<"integrity:/usr/sbin/sshd">>, <<"severity_id">> => 5,
                                   <<"title">> => <<"System binary differs from its package: /usr/sbin/sshd">>,
                                   <<"instance">> => <<"os-linux">>},
                                 #{<<"key">> => <<"low">>, <<"severity_id">> => 2, <<"title">> => <<"x">>}],
                                [#{<<"key">> => <<"group:sudo:mallory">>, <<"severity">> => 4, <<"title">> => <<"A new member">>}])},
    S = fleet_owner:signals(G, Rep, [], []),
    ?assertEqual([<<"db1">>, <<"web1">>], lists:sort(maps:keys(S))),          %% the critical ones only
    ?assertEqual([<<"drift:group:sudo:mallory">>, <<"finding:integrity:/usr/sbin/sshd">>], lists:sort(maps:keys(maps:get(<<"db1">>, S)))),
    %% web1 depends on db1, in an incident: its alert level raised
    #{<<"dependency:db1">> := #{severity := 3, title := <<"web1 depends on db1, which is in an incident">>}} = maps:get(<<"web1">>, S),
    %% an unexpected connection from web1 (to the database over SSH)
    L = [#{from => <<"web1">>, to => <<"db1">>, port => 22}],
    #{<<"lateral:web1>db1:22">> := #{severity := 4}} = maps:get(<<"web1">>, fleet_owner:signals(G, #{}, L, [])),
    #{<<"lateral:web1>db1:22">> := _} = maps:get(<<"db1">>, fleet_owner:signals(G, #{}, L, [])).

propose_test() ->
    Me = self(),
    Req = fun(R) -> Me ! {approval, R}, {ok, #{id => <<"appr_1">>}} end,
    {ok, #{<<"approval">> := <<"appr_1">>}} =
        fleet_owner:propose(<<"asset-db1">>, #{<<"action">> => <<"hold">>, <<"reason">> => <<"sshd replaced">>}, Req),
    receive {approval, #{kind := fleet, instance := <<"asset-db1">>, summary := <<"Hold db1", _/binary>>,
                         action := #{<<"name">> := <<"hold">>, <<"params">> := #{<<"target">> := <<"db1">>}}}} -> ok
    after 1000 -> error(no_approval) end,
    {ok, _} = fleet_owner:propose(<<"asset-db1">>, #{<<"action">> => <<"block_everywhere">>, <<"ip">> => <<"203.0.113.7">>,
                                                     <<"hours">> => 48, <<"reason">> => <<"x">>}, Req),
    receive {approval, #{summary := <<"Block 203.0.113.7 on every host for 48 h — x"/utf8>>}} -> ok after 1000 -> error(no) end,
    {error, <<"asset_action is for a critical asset's owner">>} = fleet_owner:propose(<<"ssh">>, #{<<"action">> => <<"hold">>}, Req),
    {error, <<"not an address: x">>} = fleet_owner:propose(<<"asset-db1">>, #{<<"action">> => <<"unblock_everywhere">>, <<"ip">> => <<"x">>}, Req),
    {error, <<"action: hold", _/binary>>} = fleet_owner:propose(<<"asset-db1">>, #{<<"action">> => <<"wipe">>}, Req).

%% the controller: instances made, signals raised once and judged, cleared; an approved hold carried out
controller_test() ->
    case whereis(fleet_ctl) of undefined -> ok; Old -> gen_server:stop(Old) end,
    Me = self(),
    Hosts = [<<"web1">>, <<"web2">>, <<"db1">>],
    persistent_term:put({?MODULE, db1}, report([#{<<"key">> => <<"integrity:/usr/sbin/sshd">>, <<"severity_id">> => 5,
                                                  <<"title">> => <<"sshd replaced">>, <<"instance">> => <<"os-linux">>}], [])),
    Fetch = fun("http://db1", _, _) -> {ok, persistent_term:get({?MODULE, db1})};
               (_, _, _) -> {ok, report([], [])} end,
    {ok, P2} = fleet_ctl:start_link(#{members => [#{name => H, url => "http://" ++ binary_to_list(H)} || H <- Hosts],
                                      mode => shadow, graph => graph(), fetch => Fetch,
                                      put_profile => fun(Pr) -> Me ! {profile, Pr}, {ok, Pr} end,
                                      raise => fun(I, K, F) -> Me ! {raised, I, K, maps:get(severity_id, F)}, ok end,
                                      clear => fun(I, K) -> Me ! {cleared, I, K}, ok end,
                                      analyse => fun(Ctl, N, Prompt) -> Me ! {analyse, N, Prompt},
                                                     gen_server:cast(Ctl, {analysis, N, <<"Hold db1: sshd was replaced.">>}) end,
                                      set_hold => fun(#{name := H}, On, _, _) -> Me ! {hold, H, On}, {ok, <<"held">>} end}),
    unlink(P2),
    flush(),
    try
        #{owners := Os} = fleet_ctl:poll(),
        Msgs = drain(),
        ?assertEqual([<<"asset-db1">>, <<"asset-web1">>], lists:sort([Id || {profile, #{<<"id">> := Id}} <- Msgs])),
        [#{<<"depends_on">> := [<<"asset-db1">>]}] = [Pr || {profile, #{<<"id">> := <<"asset-web1">>} = Pr} <- Msgs],
        ?assert(lists:member({raised, <<"asset-db1">>, <<"asset:finding:integrity:/usr/sbin/sshd">>, 5}, Msgs)),
        ?assert(lists:member({raised, <<"asset-web1">>, <<"asset:dependency:db1">>, 3}, Msgs)),
        [<<"db1">>, <<"web1">>] = lists:sort([N || {analyse, N, _} <- Msgs]),
        [#{asset := <<"db1">>, signals := [_]}, #{asset := <<"web1">>}] = Os,
        %% the analysis is kept
        #{owners := [#{asset := <<"db1">>, analyses := [#{text := <<"Hold db1: sshd was replaced.">>}]} | _]} = fleet_ctl:status(),
        %% nothing new: nothing raised or judged again
        _ = fleet_ctl:poll(),
        [] = [M || M = {T, _, _, _} <- drain(), T =:= raised],
        %% fixed: cleared on both
        persistent_term:put({?MODULE, db1}, report([], [])),
        _ = fleet_ctl:poll(),
        Cl = drain(),
        ?assert(lists:member({cleared, <<"asset-db1">>, <<"asset:finding:integrity:/usr/sbin/sshd">>}, Cl)),
        ?assert(lists:member({cleared, <<"asset-web1">>, <<"asset:dependency:db1">>}, Cl)),
        %% the owner approves a hold the agent proposed: the controller holds the tier
        {ok, #{hosts := [<<"db1">>]}} = fleet_owner:approved(#{<<"name">> => <<"hold">>, <<"params">> => #{<<"target">> => <<"db">>},
                                                               <<"instance">> => <<"asset-db1">>, <<"reason">> => <<"sshd">>},
                                                             #{decided_by => <<"Anto">>}),
        receive {hold, <<"db1">>, true} -> ok after 1000 -> error(not_held) end
    after
        gen_server:stop(P2),
        persistent_term:erase({?MODULE, db1})
    end.

drain() -> receive M -> [M | drain()] after 100 -> [] end.
flush() -> receive _ -> flush() after 50 -> ok end.
