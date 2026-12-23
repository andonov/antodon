%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% netaudit_ipt_test.erl — iptables-save parsed and evaluated, on a host with
%% ufw (SSH and HTTPS open) and Docker publishing a database on 0.0.0.0.
-module(netaudit_ipt_test).
-include_lib("eunit/include/eunit.hrl").

fixture(Name) ->
    {ok, B} = file:read_file(filename:join([code:lib_dir(netaudit), "test", "fixtures", Name])),
    B.

t() -> netaudit_ipt:parse(fixture("ufw-docker.v4")).

%% a new TCP packet from the internet to the host
in(Port) -> #{in => <<"eth0">>, src => <<"198.51.100.7">>, dst => <<"203.0.113.10">>, proto => tcp,
              dport => Port, sport => 40000, state => new, local => true}.

parse_test() ->
    T = t(),
    ?assertEqual([<<"filter">>, <<"nat">>], lists:sort(maps:keys(T))),
    #{<<"INPUT">> := #{policy := drop, rules := [R1 | _]}} = maps:get(<<"filter">>, T),
    ?assertMatch(#{n := 1, target := <<"ufw-before-input">>}, R1),
    #{<<"DOCKER">> := #{policy := undefined, rules := [D1, D2]}} = maps:get(<<"filter">>, T),
    ?assertMatch(#{dst := {<<"172.17.0.2/32">>, false}, in := {<<"docker0">>, true}, out := {<<"docker0">>, false},
                   proto := {<<"tcp">>, false}, dports := {[{5432, 5432}], false}, target := <<"ACCEPT">>}, D1),
    ?assertMatch(#{in := {<<"docker0">>, true}, target := <<"DROP">>}, D2),
    %% the DNAT's destination; multiport ranges; a match we don't evaluate
    #{<<"DOCKER">> := #{rules := [_, Dnat]}} = maps:get(<<"nat">>, T),
    ?assertEqual(<<"172.17.0.2:5432">>, maps:get(to, Dnat)),
    #{<<"ufw-user-input">> := #{rules := [_, _, Limit]}} = maps:get(<<"filter">>, T),
    ?assertMatch(#{dports := {[{8000, 8010}], false}}, Limit),
    ?assert(lists:member(<<"--set">>, maps:get(unknown, Limit))).

input_test() ->
    T = t(),
    %% allowed by ufw: SSH, HTTPS
    {accept, sure, Trace} = netaudit_ipt:eval(T, <<"filter">>, <<"INPUT">>, in(22)),
    ?assertEqual({<<"ufw-user-input">>, 1, <<"ACCEPT">>}, lists:last(Trace)),
    {accept, sure, _} = netaudit_ipt:eval(T, <<"filter">>, <<"INPUT">>, in(443)),
    %% everything else: dropped at the end (ufw-reject-input)
    {drop, sure, Trace2} = netaudit_ipt:eval(T, <<"filter">>, <<"INPUT">>, in(5432)),
    ?assertEqual({<<"ufw-reject-input">>, 1, <<"DROP">>}, lists:last(Trace2)),
    %% a rate-limited range: accepted, but the -m recent match makes it unsure
    {accept, unsure, _} = netaudit_ipt:eval(T, <<"filter">>, <<"INPUT">>, in(8005)),
    %% loopback, and replies to the host's own connections
    {accept, sure, _} = netaudit_ipt:eval(T, <<"filter">>, <<"INPUT">>, (in(5432))#{in := <<"lo">>}),
    {accept, sure, _} = netaudit_ipt:eval(T, <<"filter">>, <<"INPUT">>, (in(5432))#{state := established}).

%% the classic hole: ufw drops 5432 on the host, Docker's DNAT and FORWARD let
%% it through to the container
docker_bypass_test() ->
    T = t(),
    {dnat, sure, [_, {<<"DOCKER">>, 2, <<"DNAT">>}]} = netaudit_ipt:eval(T, <<"nat">>, <<"PREROUTING">>, in(5432)),
    Fwd = (in(5432))#{out => <<"docker0">>, dst := <<"172.17.0.2">>, local := false},
    {accept, sure, Trace} = netaudit_ipt:eval(T, <<"filter">>, <<"FORWARD">>, Fwd),
    ?assertEqual({<<"DOCKER">>, 1, <<"ACCEPT">>}, lists:last(Trace)),
    %% another port to the container: Docker drops it
    {drop, sure, _} = netaudit_ipt:eval(T, <<"filter">>, <<"FORWARD">>, Fwd#{dport := 22}),
    %% not a published port: no DNAT (the chain returns, PREROUTING's policy accepts)
    {accept, sure, _} = netaudit_ipt:eval(T, <<"nat">>, <<"PREROUTING">>, in(9999)).

cidr_test() ->
    ?assert(netaudit_ipt:in_cidr(<<"10.20.1.2">>, <<"10.20.0.0/16">>)),
    ?assertNot(netaudit_ipt:in_cidr(<<"10.21.1.2">>, <<"10.20.0.0/16">>)),
    ?assert(netaudit_ipt:in_cidr(<<"172.17.0.2">>, <<"172.17.0.2/32">>)),
    ?assert(netaudit_ipt:in_cidr(<<"172.17.0.2">>, <<"172.17.0.2">>)),
    ?assert(netaudit_ipt:in_cidr(<<"192.168.1.9">>, <<"192.168.1.0/255.255.255.0">>)),
    ?assert(netaudit_ipt:in_cidr(<<"2001:db8::1">>, <<"2001:db8::/32">>)),
    ?assertNot(netaudit_ipt:in_cidr(<<"10.0.0.1">>, <<"2001:db8::/32">>)),
    ?assert(netaudit_ipt:in_cidr(<<"8.8.8.8">>, <<"0.0.0.0/0">>)),
    ?assertEqual(unknown, netaudit_ipt:in_cidr(<<"host.example">>, <<"10.0.0.0/8">>)).

quoted_comment_test() ->
    T = netaudit_ipt:parse(<<"*filter\n:INPUT ACCEPT [0:0]\n"
                             "-A INPUT -p tcp -m tcp --dport 80 -m comment --comment \"allow web, temp\" -j ACCEPT\n"
                             "COMMIT\n">>),
    #{<<"filter">> := #{<<"INPUT">> := #{rules := [R]}}} = T,
    ?assertMatch(#{comment := <<"allow web, temp">>, target := <<"ACCEPT">>, unknown := []}, R).
