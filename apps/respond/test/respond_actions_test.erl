%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% respond_actions_test.erl — block_ip takes an address or a range (a /24 or
%% /48 at most, as its network, inbound only).
-module(respond_actions_test).
-include_lib("eunit/include/eunit.hrl").

ranges_test() ->
    V = fun(Ip) -> respond_actions:validate(<<"block_ip">>, #{<<"ip">> => Ip}) end,
    {ok, #{<<"ip">> := <<"198.19.203.0/24">>, <<"direction">> := <<"in">>}} = V(<<"198.19.203.17/24">>),
    {ok, #{<<"ip">> := <<"198.19.203.128/25">>}} = V(<<"198.19.203.200/25">>),
    {ok, #{<<"ip">> := <<"2001:db8:7::/48">>}} = V(<<"2001:db8:7:1::9/48">>),
    {ok, #{<<"ip">> := <<"203.0.113.9">>}} = V(<<"203.0.113.9/32">>),
    {ok, #{<<"ip">> := <<"203.0.113.9">>}} = V(<<"203.0.113.9">>),
    {error, <<"a range is a /24 to /32", _/binary>>} = V(<<"198.19.0.0/16">>),
    {error, <<"a range is a /48 to /128", _/binary>>} = V(<<"2001:db8::/32">>),
    {error, <<"not an IP address or range", _/binary>>} = V(<<"198.19.203.0/x">>),
    {error, <<"a range is blocked inbound only", _/binary>>} =
        respond_actions:validate(<<"block_ip">>, #{<<"ip">> => <<"198.19.203.0/24">>, <<"direction">> => <<"both">>}),
    {ok, #{<<"ip">> := <<"198.19.203.0/24">>}} = respond_actions:validate(<<"unblock_ip">>, #{<<"ip">> => <<"198.19.203.0/24">>}).
