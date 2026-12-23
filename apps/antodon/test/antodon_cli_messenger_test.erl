%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_cli_messenger_test.erl — antodon messenger: pairing the host's chat
%% with every component's notifications too, a key, the list, a revocation,
%% against a listener answering as the node's API does.
-module(antodon_cli_messenger_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2]).

-define(L, antodon_cli_messenger_test).

messenger_test_() ->
    {setup, fun setup/0, fun(_) -> cowboy:stop_listener(?L) end, fun(_) -> [
        {"no phone yet", fun() -> persistent_term:put({?L, keys}, []),
                                  {0, Out} = cli(["messenger"]), has(Out, <<"sudo antodon messenger pair <code>">>),
                                  persistent_term:erase({?L, keys}) end},
        {"pair: the host, every other component too", fun pair/0},
        {"a key, the list, a revocation", fun key/0}
    ] end}.

setup() ->
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', [{"/api/[...]", ?MODULE, probe}]}])}}),
    ok.

init(Req0, Test) ->
    {ok, B, Req} = cowboy_req:read_body(Req0),
    In = case B of <<>> -> #{}; _ -> json:decode(B) end,
    {Status, Body} = case {cowboy_req:method(Req), cowboy_req:path(Req)} of
        {<<"GET">>, <<"/api/profiles">>} ->
            {200, #{profiles => [#{id => I} || I <- [<<"accounts">>, <<"firewall">>, <<"os-linux">>, <<"ssh">>]]}};
        {<<"GET">>, <<"/api/profiles/os-linux/averato-keys">>} ->
            {200, #{keys => persistent_term:get({?L, keys}, [#{id => <<"avp_1">>, person => <<"owner">>, kind => <<"peer">>,
                                                                notify => true, notify_for => [<<"firewall">>, <<"ssh">>]}])}};
        {<<"POST">>, <<"/api/profiles/os-linux/averato-keys">>} ->
            catch Test ! {posted, In},
            case In of
                #{<<"pairing_code">> := _} -> {201, #{paired => #{id => <<"avp_1">>}, agent => <<"os-linux">>}};
                _ -> {201, #{key => <<"ak_secret">>, service_address => <<"https://guard.example">>, key_info => #{id => <<"avk_2">>}}}
            end;
        {<<"DELETE">>, <<"/api/profiles/os-linux/averato-keys/avk_2">>} -> {200, #{revoked => <<"avk_2">>}};
        {<<"PATCH">>, <<"/api/profiles/os-linux/averato-keys/avp_1">>} ->
            #{<<"notify_for">> := [<<"*">>]} = In,
            {200, #{key_info => #{id => <<"avp_1">>, notify_for => [<<"*">>]}}}
    end,
    {ok, cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, json:encode(Body), Req), Test}.

cli(Args) ->
    put(out, []),
    Collect = fun(L) -> put(out, [iolist_to_binary(L) | get(out)]) end,
    Io = #{out => Collect, err => fun(L) -> Collect([<<"ERR ">>, L]) end},
    Code = antodon_cli:run([unicode:characters_to_binary(A) || A <- Args],
                           #{url => "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)), token => "t",
                             io => Io, env => fun(_) -> false end,
                             run => fun(C) -> catch probe ! {ran, C}, ok end}),
    {Code, iolist_to_binary(lists:join(<<"\n">>, lists:reverse(get(out))))}.

has(Out, Text) -> ?assertNotEqual({nomatch, Text}, {binary:match(Out, Text), Text}).

pair() ->
    register(probe, self()),
    {0, Out} = cli(["messenger", "pair", "AV2-ABCD"]),
    has(Out, <<"Paired (avp_1)">>),
    has(Out, <<"The companion is started">>),
    receive {posted, In} ->
        ?assertMatch(#{<<"pairing_code">> := <<"AV2-ABCD">>, <<"person">> := <<"owner">>}, In),
        ?assertEqual([<<"*">>], maps:get(<<"notify_for">>, In))
    after 1000 -> error(not_posted) end,
    receive {ran, "systemctl enable --now antodon-peer.service"} -> ok after 1000 -> error(not_started) end,
    unregister(probe).

key() ->
    register(probe, self()),
    {0, Out} = cli(["messenger", "key", "Ivan"]),
    [has(Out, T) || T <- [<<"ak_secret">>, <<"https://guard.example">>, <<"Agent: os-linux">>]],
    receive {posted, #{<<"person">> := <<"Ivan">>}} -> ok after 1000 -> error(not_posted) end,
    {0, L} = cli(["messenger"]),
    [has(L, T) || T <- [<<"avp_1">>, <<"paired">>, <<"notifications on (also firewall, ssh)">>, <<"/notify group">>]],
    {0, A} = cli(["messenger", "all", "avp_1"]),
    has(A, <<"every component's notifications">>),
    {0, R} = cli(["messenger", "revoke", "avk_2"]),
    has(R, <<"Revoked avk_2">>),
    unregister(probe).
