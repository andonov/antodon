%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% fleet_graph_test.erl — the system's graph: assets, dependencies by name and
%% tier, lateral movement, blast radius, a suggested graph from what was seen.
-module(fleet_graph_test).
-include_lib("eunit/include/eunit.hrl").

graph() ->
    #{<<"assets">> => [#{<<"name">> => <<"gw">>, <<"addresses">> => [<<"10.0.0.1">>], <<"tier">> => <<"edge">>},
                       #{<<"name">> => <<"web1">>, <<"addresses">> => [<<"10.0.1.11">>], <<"tier">> => <<"web">>},
                       #{<<"name">> => <<"web2">>, <<"addresses">> => [<<"10.0.1.12">>], <<"tier">> => <<"web">>},
                       #{<<"name">> => <<"db1">>, <<"addresses">> => [<<"10.0.2.0/28">>], <<"tier">> => <<"db">>},
                       #{<<"name">> => <<"admin">>, <<"addresses">> => [<<"10.0.9.5">>]}],
      <<"depends">> => [#{<<"from">> => <<"web">>, <<"to">> => <<"db">>, <<"ports">> => [5432]},
                        #{<<"from">> => <<"gw">>, <<"to">> => <<"web">>, <<"ports">> => [80, 443]},
                        #{<<"from">> => <<"admin">>, <<"to">> => <<"*">>, <<"ports">> => [22]}]}.

parse_test() ->
    {ok, G} = fleet_graph:parse(graph()),
    ?assertEqual(<<"db1">>, fleet_graph:asset_of(<<"10.0.2.7">>, G)),
    ?assertEqual(undefined, fleet_graph:asset_of(<<"10.0.2.77">>, G)),
    {error, <<"two assets", _/binary>>} =
        fleet_graph:parse(#{<<"assets">> => [#{<<"name">> => <<"a">>, <<"addresses">> => [<<"10.0.0.1">>]},
                                             #{<<"name">> => <<"a">>, <<"addresses">> => [<<"10.0.0.2">>]}]}),
    {error, <<"not an address: x">>} = fleet_graph:parse(#{<<"assets">> => [#{<<"name">> => <<"a">>, <<"addresses">> => [<<"x">>]}]}),
    {error, <<"a dependency names no asset nor tier: dbz">>} =
        fleet_graph:parse((graph())#{<<"depends">> => [#{<<"from">> => <<"web">>, <<"to">> => <<"dbz">>}]}).

allowed_test() ->
    {ok, G} = fleet_graph:parse(graph()),
    ?assert(fleet_graph:allowed(<<"web1">>, <<"db1">>, 5432, G)),
    ?assertNot(fleet_graph:allowed(<<"web1">>, <<"db1">>, 22, G)),
    ?assertNot(fleet_graph:allowed(<<"web1">>, <<"web2">>, 22, G)),     %% web to web: lateral
    ?assert(fleet_graph:allowed(<<"admin">>, <<"web2">>, 22, G)),
    %% what blocking each would cut ("*" is not a dependency of a particular asset)
    ?assertEqual([<<"web1">>, <<"web2">>], fleet_graph:dependents(<<"db1">>, G)),
    ?assertEqual([], fleet_graph:dependents(<<"admin">>, G)).

check_test() ->
    {ok, G} = fleet_graph:parse(graph()),
    Flows = [{<<"db1">>, #{dir => in, peer => <<"10.0.1.11">>, port => 22}},          %% web1 logs into db1 over SSH
             {<<"web1">>, #{dir => out, peer => <<"10.0.2.3">>, port => 5432}},      %% allowed
             {<<"web2">>, #{dir => in, peer => <<"10.0.9.5">>, port => 22}},         %% the admin: allowed
             {<<"web2">>, #{dir => out, peer => <<"10.7.7.7">>, port => 443}}],      %% no asset
    #{unexpected := [#{from := <<"web1">>, to := <<"db1">>, port := 22}],
      unmapped := [#{peer := <<"10.7.7.7">>}]} = fleet_graph:check(Flows, G),
    ?assertEqual([#{from => <<"admin">>, to => <<"web2">>, ports => [22]},
                  #{from => <<"web1">>, to => <<"db1">>, ports => [22, 5432]}], fleet_graph:suggest(Flows, G)).

%% the controller: a lateral finding once; a goal on the database waits for the owner
controller_test() ->
    case whereis(fleet_ctl) of undefined -> ok; Old -> gen_server:stop(Old) end,
    Me = self(),
    Hosts = [<<"web1">>, <<"db1">>],
    Reports = #{<<"db1">> => #{<<"attackers">> => [], <<"blocked">> => [],
                               <<"flows">> => [#{<<"dir">> => <<"in">>, <<"peer">> => <<"10.0.1.11">>, <<"port">> => 22,
                                                 <<"user">> => <<"root">>}]},
                <<"web1">> => #{<<"attackers">> => [], <<"blocked">> => [<<"10.0.2.3">>], <<"flows">> => []}},
    {ok, P} = fleet_ctl:start_link(#{members => [#{name => H, url => "http://" ++ binary_to_list(H)} || H <- Hosts],
                                     mode => act, graph => graph(),
                                     fetch => fun("http://" ++ H, _, _) -> {ok, maps:get(list_to_binary(H), Reports)} end,
                                     send => fun(_, Ip, _, _) -> Me ! {sent, Ip}, {ok, <<"executed">>} end,
                                     raise => fun(Inst, Key, F) -> Me ! {raised, Inst, Key, F}, ok end}),
    unlink(P),
    #{decisions := [#{ip := <<"10.0.2.3">>, results := #{<<"db1">> := <<"waits for the owner: web1, web2 depend on it">>}}],
      graph := #{used := true, unexpected := 1}} = fleet_ctl:poll(),
    receive {raised, <<"firewall">>, <<"fleet:lateral:web1>db1:22">>, #{title := <<"Unexpected connection: web1 to db1 port 22">>}} -> ok
    after 1000 -> error(no_finding) end,
    receive {sent, _} -> error(sent_a_goal_on_an_asset) after 100 -> ok end,
    _ = fleet_ctl:poll(),
    receive {raised, _, _, _} -> error(raised_twice) after 100 -> ok end,
    #{suggest := [#{from := <<"web1">>, to := <<"db1">>, ports := [22]}]} = fleet_ctl:graph(),
    gen_server:stop(P).

%% the weakest member: raised once, cleared once it is not
weakest_test() ->
    case whereis(fleet_ctl) of undefined -> ok; Old -> gen_server:stop(Old) end,
    Me = self(),
    Hosts = [<<"web1">>, <<"web2">>, <<"web3">>],
    G = #{<<"assets">> => [#{<<"name">> => H, <<"addresses">> => [<<"10.0.1.", (integer_to_binary(I))/binary>>],
                             <<"tier">> => <<"web">>} || {I, H} <- lists:zip([1, 2, 3], Hosts)]},
    Strict = #{<<"ssh:passwordauthentication">> => <<"no">>},
    persistent_term:put({?MODULE, web3}, #{<<"ssh:passwordauthentication">> => <<"yes">>}),
    Fetch = fun("http://" ++ H, _, _) ->
                P = case H of "web3" -> persistent_term:get({?MODULE, web3}); _ -> Strict end,
                {ok, #{<<"attackers">> => [], <<"blocked">> => [], <<"flows">> => [], <<"posture">> => P}}
            end,
    {ok, Pid} = fleet_ctl:start_link(#{members => [#{name => H, url => "http://" ++ binary_to_list(H)} || H <- Hosts],
                                       mode => shadow, graph => G, fetch => Fetch,
                                       raise => fun(C, K, F) -> Me ! {raised, C, K, maps:get(severity_id, F)}, ok end,
                                       clear => fun(C, K) -> Me ! {cleared, C, K}, ok end}),
    unlink(Pid),
    try
        #{graph := #{weaker_than_their_tier := [#{host := <<"web3">>}]}} = fleet_ctl:poll(),
        Key = <<"fleet:posture:web3:ssh:passwordauthentication">>,
        receive {raised, <<"ssh">>, Key, 4} -> ok after 1000 -> error(not_raised) end,
        _ = fleet_ctl:poll(),
        receive {raised, _, _, _} -> error(raised_twice) after 100 -> ok end,
        %% fixed
        persistent_term:put({?MODULE, web3}, Strict),
        #{graph := #{weaker_than_their_tier := []}} = fleet_ctl:poll(),
        receive {cleared, <<"ssh">>, Key} -> ok after 1000 -> error(not_cleared) end
    after
        gen_server:stop(Pid),
        persistent_term:erase({?MODULE, web3})
    end.

%% holding a tier from the fleet: each of its members whole; who depends on it
hold_test() ->
    case whereis(fleet_ctl) of undefined -> ok; Old -> gen_server:stop(Old) end,
    Me = self(),
    Hosts = [<<"web1">>, <<"web2">>, <<"db1">>],
    {ok, P} = fleet_ctl:start_link(#{members => [#{name => H, url => "http://" ++ binary_to_list(H)} || H <- Hosts],
                                     mode => shadow, graph => graph(),
                                     fetch => fun(_, _, _) -> {error, test} end,
                                     set_hold => fun(#{name := H}, On, _, R) -> Me ! {hold, H, On, R},
                                                     {ok, case On of true -> <<"held">>; false -> <<"released">> end} end}),
    unlink(P),
    try
        {ok, #{hosts := [<<"db1">>], dependents := [<<"web1">>, <<"web2">>], results := #{<<"db1">> := <<"held">>}}} =
            fleet_ctl:hold(<<"db">>, true, <<"Anto">>, <<"incident on the database">>),
        receive {hold, <<"db1">>, true, <<"incident on the database">>} -> ok after 1000 -> error(not_held) end,
        #{holds := [#{target := <<"db">>}]} = fleet_ctl:status(),
        {ok, #{hosts := [<<"web1">>, <<"web2">>]}} = fleet_ctl:hold(<<"web">>, true, <<"Anto">>, null),
        {error, <<"no member is that asset", _/binary>>} = fleet_ctl:hold(<<"mail">>, true, <<"Anto">>, null),
        {ok, _} = fleet_ctl:hold(<<"db">>, false, <<"Anto">>, null),
        receive {hold, <<"db1">>, false, _} -> ok after 1000 -> error(not_released) end,
        #{holds := [#{target := <<"web">>}]} = fleet_ctl:status()
    after gen_server:stop(P)
    end.
