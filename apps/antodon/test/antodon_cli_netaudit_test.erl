%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_cli_netaudit_test.erl — antodon firewall-audit, against a listener
%% that answers with a real report (netaudit_analyze on ufw and Docker
%% publishing a database past it), as the node's API sends it.
-module(antodon_cli_netaudit_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2]).
-ifdef(TEST).
-export([setup/0, cli/1]).
-endif.

-define(L, antodon_cli_netaudit_test).

audit_test_() ->
    {setup, fun setup/0, fun(_) -> cowboy:stop_listener(?L) end, fun(_) -> [
        {"the last report", fun last/0},
        {"--run, --chains", fun run_chains/0},
        {"no audit yet: one is run; a failed one", fun none_yet/0},
        {"usage", fun usage/0}
    ] end}.

setup() ->
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', [{"/api/v1/[...]", ?MODULE, []}]}])}}),
    persistent_term:put({?MODULE, mode}, report).

%% the node's API: GET /api/v1/netaudit, POST /api/v1/netaudit/run
init(Req, S) ->
    Path = cowboy_req:path(Req),
    persistent_term:put({?MODULE, last}, {cowboy_req:method(Req), Path}),
    {Status, Body} = case {persistent_term:get({?MODULE, mode}), cowboy_req:method(Req)} of
        {none, <<"GET">>} -> {200, #{at => null}};
        {failed, _} -> {200, #{at => 1, error => <<"this helper does not read the network: update antodon-helper">>}};
        {_, _} -> {200, report()}
    end,
    {ok, cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req), S}.

report() ->
    {ok, V4} = file:read_file(filename:join([code:lib_dir(netaudit), "test", "fixtures", "ufw-docker.v4"])),
    Net = #{<<"iptables">> => #{<<"v4">> => V4, <<"v6">> => <<>>},
            <<"routes">> => #{<<"v4">> => [#{<<"dst">> => <<"default">>, <<"gateway">> => <<"203.0.113.1">>, <<"dev">> => <<"eth0">>},
                                           #{<<"dst">> => <<"172.17.0.0/16">>, <<"dev">> => <<"docker0">>}]},
            <<"addresses">> => [#{<<"ifname">> => <<"eth0">>, <<"addr_info">> => [#{<<"family">> => <<"inet">>, <<"local">> => <<"203.0.113.10">>, <<"scope">> => <<"global">>}]}],
            <<"sysctl">> => #{<<"net.ipv4.ip_forward">> => <<"1">>}},
    Docker = #{<<"available">> => true, <<"networks">> => [],
               <<"containers">> => [#{<<"Id">> => <<"0123456789abcdef">>, <<"Name">> => <<"/db">>,
                                      <<"Config">> => #{<<"Image">> => <<"postgres:16">>}, <<"State">> => #{<<"Status">> => <<"running">>},
                                      <<"HostConfig">> => #{<<"NetworkMode">> => <<"bridge">>},
                                      <<"NetworkSettings">> => #{<<"Networks">> => #{<<"bridge">> => #{<<"IPAddress">> => <<"172.17.0.2">>}},
                                                                 <<"Ports">> => #{<<"5432/tcp">> => [#{<<"HostIp">> => <<"0.0.0.0">>, <<"HostPort">> => <<"5432">>}]}}}]},
    Listening = [#{proto => tcp, local => {<<"0.0.0.0">>, 22}, state => 16#0A}],
    (netaudit_analyze:analyze(Net, Docker, Listening))#{at => 1797800000000, took_ms => 420, errors => #{}}.

cli(Args) ->
    put(out, []),
    Collect = fun(L) -> put(out, [iolist_to_binary(L) | get(out)]) end,
    Io = #{out => Collect, err => fun(L) -> Collect([<<"ERR ">>, L]) end},
    Code = antodon_cli:run([unicode:characters_to_binary(A) || A <- Args],
                           #{url => "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)), token => "t", io => Io,
                             env => fun(_) -> false end}),
    {Code, iolist_to_binary(lists:join(<<"\n">>, lists:reverse(get(out))))}.

has(Out, Text) -> ?assertNotEqual({nomatch, Text}, {binary:match(Out, Text), Text}).

last() ->
    persistent_term:put({?MODULE, mode}, report),
    {0, Out} = cli(["firewall-audit"]),
    ?assertEqual({<<"GET">>, <<"/api/v1/netaudit">>}, persistent_term:get({?MODULE, last})),
    [has(Out, T) || T <- [<<"public side  eth0  203.0.113.10">>,
                          <<"HIGH          Container db: database port 5432/tcp published to the internet, past the host firewall">>,
                          <<"DOCKER-USER">>,                                     %% the recommendation
                          <<"tcp/22    203.0.113.10">>, <<"exposed">>, <<"ufw-user-input #1 ACCEPT">>,
                          <<"  db  postgres:16  running  network bridge">>,
                          <<"bridge          172.17.0.2      route 172.17.0.0/16 dev docker0">>,
                          <<"publishes 0.0.0.0:5432 -> 5432/tcp  REACHABLE FROM THE INTERNET (the host's input chain would have dropped it)">>,
                          <<"rule      nat/DOCKER #2">>,
                          <<"default               via 203.0.113.1">>,
                          <<"IPv4 filter/INPUT                         drop    3">>,
                          <<"IPv4 nat/PREROUTING                       accept  1">>]],
    %% without --chains: no rule lines under the chains
    ?assertEqual(nomatch, binary:match(Out, <<"      #1 -A INPUT">>)).

run_chains() ->
    persistent_term:put({?MODULE, mode}, report),
    {0, Out} = cli(["firewall-audit", "--run", "--chains"]),
    ?assertEqual({<<"POST">>, <<"/api/v1/netaudit/run">>}, persistent_term:get({?MODULE, last})),
    has(Out, <<"      #1 -A INPUT -j ufw-before-input">>).

none_yet() ->
    persistent_term:put({?MODULE, mode}, none),
    {0, _} = cli(["firewall-audit"]),
    ?assertEqual({<<"POST">>, <<"/api/v1/netaudit/run">>}, persistent_term:get({?MODULE, last})),
    persistent_term:put({?MODULE, mode}, failed),
    {1, Out} = cli(["firewall-audit"]),
    has(Out, <<"ERR The last audit could not read the network: this helper does not read the network">>).

usage() ->
    {2, Out} = cli(["firewall-audit", "--everything"]),
    has(Out, <<"firewall-audit [--run] [--chains]">>).

%% The installed command (packaging/bin/antodon) hands every argument to the
%% CLI as given: with erl's -run, arguments from the first "-..." on were
%% lost (--run, --hours, --all never arrived).
wrapper_passes_flags_test() ->
    Home = filename:dirname(filename:dirname(code:lib_dir(antodon))),   %% _build/<profile>
    Wrapper = filename:join(element(2, file:get_cwd()), "packaging/bin/antodon"),
    Out = os:cmd("ANTODON_HOME='" ++ Home ++ "' sh '" ++ Wrapper ++ "' firewall-audit --everything 2>&1; echo \"<exit $?>\""),
    %% the flag arrived: refused as a usage error (without it the command
    %% would have tried the node: exit 1)
    ?assertNotEqual(nomatch, string:find(Out, "firewall-audit [--run] [--chains]\nusage:")),
    ?assertNotEqual(nomatch, string:find(Out, "<exit 2>")).
