%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% netaudit_analyze_test.erl — the audit on a synthetic host: ufw allows SSH
%% and HTTPS, Docker publishes a database on 0.0.0.0:5432 (past ufw), IPv6 is
%% not filtered, forwarding is on, there are two default routes.
-module(netaudit_analyze_test).
-include_lib("eunit/include/eunit.hrl").

-export([net/0, docker/0]).      %% for netaudit_test

fixture(Name) ->
    {ok, B} = file:read_file(filename:join([code:lib_dir(netaudit), "test", "fixtures", Name])),
    B.

net() ->
    #{<<"iptables">> => #{<<"v4">> => fixture("ufw-docker.v4"),
                          <<"v6">> => <<"*filter\n:INPUT ACCEPT [0:0]\n:FORWARD DROP [0:0]\n:OUTPUT ACCEPT [0:0]\nCOMMIT\n">>},
      <<"iptables_legacy">> => <<"absent">>,
      <<"routes">> => #{<<"v4">> => [#{<<"dst">> => <<"default">>, <<"gateway">> => <<"203.0.113.1">>, <<"dev">> => <<"eth0">>},
                                     #{<<"dst">> => <<"default">>, <<"gateway">> => <<"203.0.113.2">>, <<"dev">> => <<"eth0">>},
                                     #{<<"dst">> => <<"203.0.113.0/24">>, <<"dev">> => <<"eth0">>},
                                     #{<<"dst">> => <<"172.17.0.0/16">>, <<"dev">> => <<"docker0">>},
                                     #{<<"dst">> => <<"10.8.0.0/24">>, <<"dev">> => <<"tun0">>, <<"table">> => <<"vpn">>}],
                        <<"v6">> => [#{<<"dst">> => <<"default">>, <<"gateway">> => <<"fe80::1">>, <<"dev">> => <<"eth0">>}]},
      <<"rules">> => #{<<"v4">> => [], <<"v6">> => []},
      <<"addresses">> => [#{<<"ifname">> => <<"lo">>, <<"addr_info">> => [#{<<"family">> => <<"inet">>, <<"local">> => <<"127.0.0.1">>, <<"prefixlen">> => 8, <<"scope">> => <<"host">>}]},
                          #{<<"ifname">> => <<"eth0">>, <<"addr_info">> => [#{<<"family">> => <<"inet">>, <<"local">> => <<"203.0.113.10">>, <<"prefixlen">> => 24, <<"scope">> => <<"global">>},
                                                                            #{<<"family">> => <<"inet6">>, <<"local">> => <<"2001:db8:1::10">>, <<"prefixlen">> => 64, <<"scope">> => <<"global">>}]},
                          #{<<"ifname">> => <<"docker0">>, <<"addr_info">> => [#{<<"family">> => <<"inet">>, <<"local">> => <<"172.17.0.1">>, <<"prefixlen">> => 16, <<"scope">> => <<"global">>}]}],
      <<"sysctl">> => #{<<"net.ipv4.ip_forward">> => <<"1">>, <<"net.ipv4.conf.all.rp_filter">> => <<"0">>,
                        <<"net.ipv4.conf.default.rp_filter">> => <<"0">>, <<"net.ipv4.conf.all.accept_source_route">> => <<"0">>},
      <<"nft">> => #{<<"nftables">> => [#{<<"chain">> => #{<<"family">> => <<"inet">>, <<"table">> => <<"antodon">>, <<"name">> => <<"input">>,
                                                           <<"hook">> => <<"input">>, <<"prio">> => -10, <<"policy">> => <<"accept">>}},
                                        #{<<"chain">> => #{<<"family">> => <<"ip">>, <<"table">> => <<"filter">>, <<"name">> => <<"INPUT">>,
                                                           <<"hook">> => <<"input">>, <<"prio">> => 0, <<"policy">> => <<"drop">>}}]}}.

docker() ->
    #{<<"available">> => true,
      <<"networks">> => [#{<<"Name">> => <<"bridge">>, <<"Id">> => <<"aaaaaaaaaaaaaaaa">>, <<"Driver">> => <<"bridge">>,
                           <<"Options">> => #{<<"com.docker.network.bridge.name">> => <<"docker0">>}}],
      <<"containers">> => [
          #{<<"Id">> => <<"0123456789abcdef0123">>, <<"Name">> => <<"/db">>,
            <<"Config">> => #{<<"Image">> => <<"postgres:16">>}, <<"State">> => #{<<"Status">> => <<"running">>},
            <<"HostConfig">> => #{<<"NetworkMode">> => <<"bridge">>, <<"Privileged">> => false},
            <<"NetworkSettings">> => #{<<"Networks">> => #{<<"bridge">> => #{<<"IPAddress">> => <<"172.17.0.2">>, <<"Gateway">> => <<"172.17.0.1">>}},
                                       <<"Ports">> => #{<<"5432/tcp">> => [#{<<"HostIp">> => <<"0.0.0.0">>, <<"HostPort">> => <<"5432">>}]}}},
          #{<<"Id">> => <<"fedcba9876543210fedc">>, <<"Name">> => <<"/admin">>,
            <<"Config">> => #{<<"Image">> => <<"adminer">>}, <<"State">> => #{<<"Status">> => <<"running">>},
            <<"HostConfig">> => #{<<"NetworkMode">> => <<"host">>, <<"Privileged">> => true},
            <<"NetworkSettings">> => #{<<"Networks">> => #{<<"host">> => #{<<"IPAddress">> => <<>>}}, <<"Ports">> => #{}}}]}.

%% listening: SSH on all, a web server on all (IPv6 too), redis on localhost
listeners() ->
    [#{proto => tcp, local => {<<"0.0.0.0">>, 22}, state => 16#0A},
     #{proto => tcp6, local => {<<"::">>, 8080}, state => 16#0A},
     #{proto => tcp, local => {<<"0.0.0.0">>, 8080}, state => 16#0A},
     #{proto => tcp, local => {<<"127.0.0.1">>, 6379}, state => 16#0A},
     #{proto => tcp, local => {<<"203.0.113.10">>, 40000}, state => 16#01}].     %% a connection, not a listener

report() -> netaudit_analyze:analyze(net(), docker(), listeners()).

keys(R) -> [maps:get(key, F) || F <- maps:get(findings, R)].

public_side_test() ->
    #{public := P} = report(),
    ?assertEqual(#{interfaces => [<<"eth0">>], v4 => [<<"203.0.113.10">>], v6 => [<<"2001:db8:1::10">>]}, P).

exposures_test() ->
    #{exposures := Es} = report(),
    Get = fun(Fam, Port) -> [E || #{family := F, port := Pt} = E <- Es, F =:= Fam, Pt =:= Port] end,
    %% SSH: allowed by ufw
    [#{status := exposed, decided_by := #{chain := <<"ufw-user-input">>, rule := 1}}] = Get(v4, 22),
    %% 8080 on IPv4: ufw drops it; on IPv6 (no rules, policy ACCEPT): open
    [#{status := filtered}] = Get(v4, 8080),
    [#{status := exposed, address := <<"2001:db8:1::10">>}] = Get(v6, 8080),
    %% localhost and connections are not exposures
    ?assertEqual([], Get(v4, 6379)),
    ?assertEqual([], Get(v4, 40000)).

findings_test() ->
    R = report(),
    Ks = keys(R),
    [?assert(lists:member(K, Ks)) || K <- [<<"netaudit:exposed:v4:tcp/22">>, <<"netaudit:exposed:v6:tcp/8080">>,
                                           <<"netaudit:docker:db:5432/tcp">>, <<"netaudit:ipv6-open">>,
                                           <<"netaudit:docker:privileged:admin">>, <<"netaudit:docker:host-network:admin">>,
                                           <<"netaudit:sysctl:rp-filter-off">>, <<"netaudit:routes:defaults:IPv4">>,
                                           <<"netaudit:input-accept:IPv6">>]],
    %% FORWARD's policy is DROP: no open-forwarding finding; ufw's v4 input drops: none for IPv4
    ?assertNot(lists:member(<<"netaudit:forward-open">>, Ks)),
    ?assertNot(lists:member(<<"netaudit:input-accept:IPv4">>, Ks)),
    ?assertNot(lists:member(<<"netaudit:exposed:v4:tcp/8080">>, Ks)),
    %% the most severe first: the database past the host firewall
    [#{key := <<"netaudit:docker:db:5432/tcp">>, severity := 4, title := T} | _] = maps:get(findings, R),
    ?assertNotEqual(nomatch, binary:match(T, <<"past the host firewall">>)).

containers_test() ->
    #{containers := [Db, Admin]} = report(),
    #{name := <<"db">>, image := <<"postgres:16">>, networks := [#{bridge := <<"docker0">>,
                                                                   route := #{dst := <<"172.17.0.0/16">>, dev := <<"docker0">>}}],
      ports := [P]} = Db,
    #{reach := internet, host_port := 5432, container_ip := <<"172.17.0.2">>, host_input_would := drop,
      nat := [_, #{chain := <<"DOCKER">>, target := <<"DNAT">>}]} = P,
    %% the rules that name it: filter DOCKER's ACCEPT, nat DOCKER's DNAT
    ?assertEqual([{<<"filter">>, <<"DOCKER">>}, {<<"nat">>, <<"DOCKER">>}],
                 lists:sort([{T, C} || #{table := T, chain := C} <- maps:get(rules, Db)])),
    #{name := <<"admin">>, privileged := true, network_mode := <<"host">>, ports := []} = Admin.

%% Publishing on 127.0.0.1 is not an exposure; a DOCKER-USER drop closes it.
closed_test() ->
    D = docker(),
    [Db | Rest] = maps:get(<<"containers">>, D),
    Local = Db#{<<"NetworkSettings">> := (maps:get(<<"NetworkSettings">>, Db))#{<<"Ports">> := #{<<"5432/tcp">> => [#{<<"HostIp">> => <<"127.0.0.1">>, <<"HostPort">> => <<"5432">>}]}}},
    #{containers := [#{ports := [#{reach := local_only}]} | _]} =
        netaudit_analyze:analyze(net(), D#{<<"containers">> := [Local | Rest]}, []),
    N = net(),
    V4 = binary:replace(fixture("ufw-docker.v4"), <<"-A DOCKER-USER -j RETURN">>,
                        <<"-A DOCKER-USER -i eth0 -p tcp -m tcp --dport 5432 -j DROP\n-A DOCKER-USER -j RETURN">>),
    R = netaudit_analyze:analyze(N#{<<"iptables">> := (maps:get(<<"iptables">>, N))#{<<"v4">> := V4}}, D, []),
    #{containers := [#{ports := [#{reach := blocked_in_forward}]} | _]} = R,
    ?assertNot(lists:member(<<"netaudit:docker:db:5432/tcp">>, keys(R))).

legacy_iptables_test() ->
    N = net(),
    K = <<"netaudit:iptables-legacy">>,
    %% installed, no legacy table loaded: nothing hidden, no finding
    R0 = netaudit_analyze:analyze(N#{<<"iptables_legacy">> => #{<<"installed">> => true, <<"tables_v4">> => null,
                                                              <<"tables_v6">> => null}}, #{}, []),
    ?assertNot(lists:member(K, keys(R0))),
    %% tables loaded: their rules are unseen
    R1 = netaudit_analyze:analyze(N#{<<"iptables_legacy">> => #{<<"installed">> => true, <<"tables_v4">> => [<<"nat">>, <<"filter">>],
                                                              <<"tables_v6">> => []}}, #{}, []),
    [#{severity := 3, detail := D}] = [F || #{key := X} = F <- maps:get(findings, R1), X =:= K],
    ?assertNotEqual(nomatch, binary:match(D, <<"IPv4 nat, IPv4 filter">>)),
    %% an older helper: installed only
    R2 = netaudit_analyze:analyze(N#{<<"iptables_legacy">> => <<"present, not read (needs raw sockets)">>}, #{}, []),
    [#{severity := 1}] = [F || #{key := X} = F <- maps:get(findings, R2), X =:= K].

port_classes_test() ->
    {<<"STUN/TURN">>, 1} = netaudit_analyze:port_class(udp, 3478),
    {<<"STUN/TURN">>, 1} = netaudit_analyze:port_class(tcp, 3479),
    {<<"MQTT over TLS">>, 2} = netaudit_analyze:port_class(tcp, 8883),
    {<<"MQTT (no TLS)">>, 3} = netaudit_analyze:port_class(tcp, 1883),
    {<<"service">>, 3} = netaudit_analyze:port_class(tcp, 12345).

ipv6_forwarding_and_dhcp_test() ->
    N = net(),
    Sys = (maps:get(<<"sysctl">>, N))#{<<"net.ipv6.conf.all.forwarding">> => <<"1">>},
    V6 = <<"*filter\n:INPUT DROP [0:0]\n:FORWARD ACCEPT [0:0]\nCOMMIT\n">>,
    %% IPv4 as on a host without a firewall, but FORWARD dropping
    V4 = <<"*filter\n:INPUT ACCEPT [0:0]\n:FORWARD DROP [0:0]\nCOMMIT\n">>,
    R = netaudit_analyze:analyze(N#{<<"sysctl">> := Sys, <<"iptables">> := #{<<"v4">> => V4, <<"v6">> => V6}},
                                 #{<<"available">> => false},
                                 [#{proto => udp, local => {<<"0.0.0.0">>, 68}, state => 7}]),
    ?assert(lists:member(<<"netaudit:forward-open:IPv6">>, keys(R))),
    ?assertNot(lists:member(<<"netaudit:forward-open">>, keys(R))),           %% IPv4's FORWARD drops
    [#{severity := 1, title := <<"DHCP client port 68/udp", _/binary>>}] =
        [F || #{key := <<"netaudit:exposed:v4:udp/68">>} = F <- maps:get(findings, R)].

shadowed_and_nft_test() ->
    V4 = <<"*filter\n:INPUT DROP [0:0]\n-A INPUT -j ACCEPT\n-A INPUT -p tcp --dport 22 -j ACCEPT\n"
           "-A INPUT -p tcp --dport 80 -j ACCEPT\nCOMMIT\n">>,
    N = net(),
    R = netaudit_analyze:analyze(N#{<<"iptables">> := #{<<"v4">> => V4, <<"v6">> => <<>>}}, #{<<"available">> => false}, []),
    ?assert(lists:member(<<"netaudit:shadowed:IPv4:filter:INPUT:2">>, keys(R))),
    %% nftables' own tables (not iptables-nft's): Antodon's
    #{chains := #{nft_other := [#{table := <<"antodon">>, hook := <<"input">>}]}} = R.

nothing_read_test() ->
    %% the helper could not read anything: an empty report, no crash
    R = netaudit_analyze:analyze(#{<<"iptables">> => #{<<"v4">> => #{<<"error">> => <<"x">>}},
                                  <<"routes">> => #{<<"v4">> => #{<<"error">> => <<"x">>}},
                                  <<"addresses">> => #{<<"error">> => <<"x">>}},
                                #{<<"available">> => false, <<"reason">> => <<"no Docker socket">>}, []),
    #{containers := [], exposures := [], docker := #{available := false}} = R.
