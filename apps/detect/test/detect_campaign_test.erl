%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_campaign_test.erl — coordinated attacks: a shared password list, one
%% network, one address on several services, a distributed surge; who is
%% asked to be blocked (enough attempts, recent, not a proxy, once, at most 20
%% an evaluation); the attempts arriving through the real parsers and rules.
-module(detect_campaign_test).
-include_lib("eunit/include/eunit.hrl").

-define(T0, 1_797_900_000_000).

add_all(S, Attempts) ->
    lists:foldl(fun({Kind, Ip, F, T}, Acc) -> detect_campaign:add(Acc, Kind, #{ip => Ip, feature => F}, T) end, S, Attempts).

ssh(Ip, Names, T0) -> [{ssh, Ip, N, T0 + I * 1000} || {I, N} <- lists:enumerate(Names)].

types(Cs) -> lists:sort([{maps:get(type, C), length(maps:get(members, C))} || C <- Cs]).

dictionary_test() ->
    List = [<<"root">>, <<"claude">>, <<"hermes">>],
    Bots = [<<"198.51.100.", (integer_to_binary(I))/binary>> || I <- [11, 22, 33, 44, 55, 66]],
    %% six addresses in six networks, one list, three attempts each: each under every per-address rule
    S = add_all(detect_campaign:new(), lists:append([ssh(<<"203.0.", (integer_to_binary(I))/binary, ".9">>, List, ?T0)
                                                     || I <- lists:seq(1, 6)])),
    {[#{type := <<"dictionary">>, component := <<"ssh">>, members := Ms, title := T}], _} = detect_campaign:evaluate(S, ?T0 + 60_000),
    ?assertEqual(6, length(Ms)),
    ?assertNotEqual(nomatch, binary:match(T, <<"6 addresses share one password list (claude, hermes, root)">>)),
    %% four with that list: not yet a campaign; root alone is everyone's, not a list
    S4 = add_all(detect_campaign:new(), lists:append([ssh(B, List, ?T0) || B <- lists:sublist([<<"192.0.2.1">>, <<"192.0.3.1">>,
                                                                                               <<"192.0.4.1">>, <<"192.0.5.1">>], 4)])),
    {[], _} = detect_campaign:evaluate(S4, ?T0 + 60_000),
    Sroot = add_all(detect_campaign:new(), lists:append([ssh(<<"203.0.", (integer_to_binary(I))/binary, ".9">>, [<<"root">>, <<"root">>], ?T0)
                                                         || I <- lists:seq(1, 8)])),
    {[], _} = detect_campaign:evaluate(Sroot, ?T0 + 60_000),
    _ = Bots.

network_and_multi_test() ->
    %% attackers (10 failed logons each: the slow brute force's level) in one /24
    Net = [{ssh, <<"198.19.39.", (integer_to_binary(I))/binary>>, <<"root">>, ?T0 + I * 100 + K} || I <- [1, 2, 3, 4], K <- lists:seq(1, 10)],
    %% an office's users mistyping (2 each) in another: not attackers, no campaign
    Office = [{ssh, <<"198.51.100.", (integer_to_binary(100 + I))/binary>>, <<"alice">>, ?T0 + I} || I <- lists:seq(1, 12), _ <- [1, 2]],
    V6 = [{scan, <<"2001:db8:7:", (integer_to_binary(I))/binary, "::1">>, P, ?T0 + I} || I <- [1, 2, 3, 4], P <- [23, 3389]],
    Multi = [{ssh, <<"203.0.113.50">>, <<"admin">>, ?T0}, {scan, <<"203.0.113.50">>, 3389, ?T0 + 1}, {web, <<"203.0.113.50">>, <<"/.env">>, ?T0 + 2}],
    %% a user mistyping on SSH and a web login: credentials only, not several services attacked
    Typos = [{ssh, <<"198.51.100.200">>, <<"bob">>, ?T0}, {ssh, <<"198.51.100.200">>, <<"bob">>, ?T0 + 1},
             {weblogin, <<"198.51.100.200">>, undefined, ?T0 + 2}],
    S = add_all(detect_campaign:new(), Net ++ Office ++ V6 ++ Multi ++ Typos),
    {Cs, _} = detect_campaign:evaluate(S, ?T0 + 60_000),
    ?assertEqual([{<<"multi">>, 1}, {<<"network">>, 4}, {<<"network">>, 4}], types(Cs)),
    ?assertEqual(lists:sort([<<"campaign:network:198.19.39.0/24">>, <<"campaign:network:2001:db8:7::/48">>,
                             <<"campaign:multi:203.0.113.50">>]), lists:sort([maps:get(key, C) || C <- Cs])),
    %% an hour later it is all forgotten
    {[], #{ips := Ips}} = detect_campaign:evaluate(S, ?T0 + 3_700_000),
    ?assertEqual(0, map_size(Ips)).

surge_test() ->
    Slot = 600_000,
    Now = ?T0 - (?T0 rem Slot) + 300_000,
    %% the hour before: 3 addresses a slot; now 30, some of them three times
    Before = [{ssh, <<"198.18.", (integer_to_binary(Sl))/binary, ".", (integer_to_binary(I))/binary>>, <<"root">>, Now - Sl * Slot}
              || Sl <- lists:seq(1, 12), I <- [1, 2, 3]]
             %% history: the detector has seen SSH attacks for over 2 hours
             ++ [{ssh, <<"198.18.200.1">>, <<"root">>, Now - 7_300_000}],
    Burst = [{ssh, <<"100.64.0.", (integer_to_binary(I))/binary>>, <<"root">>, Now - 1000 * K} || I <- lists:seq(1, 30), K <- lists:seq(1, (I rem 3) + 1)],
    {Cs, _} = detect_campaign:evaluate(add_all(detect_campaign:new(), Before ++ Burst), Now),
    [#{type := <<"surge">>, min_attempts := 3, title := T}] = [C || #{type := <<"surge">>} = C <- Cs],
    ?assertNotEqual(nomatch, binary:match(T, <<"Distributed SSH attack: 30 addresses in 10 minutes (usually 3)">>)),
    %% without 2 hours of history: not known what is usual, no surge
    Recent = [A || {_, _, _, At} = A <- Before, At >= Now - 3_600_000],
    {Cs0, _} = detect_campaign:evaluate(add_all(detect_campaign:new(), Recent ++ Burst), Now),
    ?assertEqual([], [C || #{type := <<"surge">>} = C <- Cs0]),
    %% 10 attackers: too few to be a surge
    {Cs2, _} = detect_campaign:evaluate(add_all(detect_campaign:new(), Before ++ lists:sublist(Burst, 15)), Now),
    ?assertEqual([], [C || #{type := <<"surge">>} = C <- Cs2]).

%% -- the process: who is asked ---------------------------------------------------------------

process_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [fun asks/0, fun through_rules/0, fun ranges/0] end}.

setup() ->
    File = filename:join(element(2, file:get_cwd()), "_build/test/campaign-proxies.list"),
    ok = filelib:ensure_dir(File),
    ok = file:write_file(File, <<"162.158.0.0/15\n">>),
    application:set_env(detect, proxies_file, File),
    Me = self(),
    persistent_term:put({?MODULE, to}, Me),
    case whereis(detect_campaign) of undefined -> ok; Old -> gen_server:stop(Old) end,
    persistent_term:put({?MODULE, room}, 100),
    {ok, P} = detect_campaign:start_link(#{request => fun(Inst, Ip, C) ->
                                                         persistent_term:get({?MODULE, to}) ! {req, Inst, Ip, maps:get(key, C)}
                                                     end,
                                           headroom => fun() -> persistent_term:get({?MODULE, room}) end}),
    unlink(P),
    P.

cleanup(P) ->
    gen_server:stop(P),
    application:unset_env(detect, proxies_file).

reqs() -> receive {req, I, Ip, K} -> [{I, Ip, K} | reqs()] after 100 -> [] end.

tick() -> detect_campaign ! tick, _ = sys:get_state(detect_campaign), ok.

event(Ip, User, T) ->
    #{<<"class_uid">> => 3002, <<"time">> => T, <<"src_endpoint">> => #{<<"ip">> => Ip}, <<"user">> => #{<<"name">> => User}}.

asks() ->
    persistent_term:put({?MODULE, to}, self()),
    Now = erlang:system_time(millisecond),
    List = [<<"oracle">>, <<"postgres">>],
    %% 25 bots with one list, two attempts each; one bot with a single attempt; one a proxy
    Bots = [<<"203.0.", (integer_to_binary(I))/binary, ".7">> || I <- lists:seq(1, 25)],
    [detect_campaign:observe(ssh, event(B, U, Now - 1000), false) || B <- Bots, U <- List],
    [detect_campaign:observe(ssh, event(<<"162.158.1.1">>, U, Now - 1000), false) || U <- List],
    [detect_campaign:observe(ssh, event(<<"203.0.99.7">>, U, Now - 1000), false) || U <- [<<"postgres">>, <<"oracle">>]],
    tick(),
    First = reqs(),
    ?assertEqual(20, length(First)),                              %% at most 20 an evaluation
    ?assert(lists:all(fun({<<"ssh">>, _, <<"campaign:dictionary:ssh:", _/binary>>}) -> true end, First)),
    ?assertNot(lists:keymember(<<"162.158.1.1">>, 2, First)),     %% never a proxy
    tick(),
    Second = reqs(),
    ?assertEqual(6, length(Second)),                              %% the rest (26 members, the proxy out)
    ?assertEqual([], [Ip || {_, Ip, _} <- Second, lists:keymember(Ip, 2, First)]),   %% each once
    tick(),
    ?assertEqual([], reqs()),
    #{campaigns := [#{type := <<"dictionary">>, size := 27}]} = detect_campaign:status(),
    %% the guard's headroom: none left, nothing asked; then room for 2
    persistent_term:put({?MODULE, room}, 0),
    [detect_campaign:observe(ssh, event(<<"203.0.", (integer_to_binary(I))/binary, ".7">>, U, Now), false)
     || I <- lists:seq(40, 44), U <- List],
    tick(),
    ?assertEqual([], reqs()),
    persistent_term:put({?MODULE, room}, 2),
    tick(),
    ?assertEqual(2, length(reqs())),
    persistent_term:put({?MODULE, room}, 100),
    tick(),
    ?assertEqual(3, length(reqs())).

%% The attempts come from the shipped rules, through the real parsers.
through_rules() ->
    persistent_term:put({?MODULE, to}, self()),
    case whereis(detect_rules) of undefined -> ok; Old -> gen_server:stop(Old) end,
    {ok, R} = detect_rules:start_link(#{on_hit => none}), unlink(R),
    try
        Now = erlang:system_time(millisecond),
        Journal = fun(Msg, T) ->
                      {ok, E} = ocsf:from_record(collect_journald:record(
                          #{<<"SYSLOG_IDENTIFIER">> => <<"sshd">>, <<"MESSAGE">> => Msg, <<"_HOSTNAME">> => <<"h">>,
                            <<"__REALTIME_TIMESTAMP">> => integer_to_binary(T * 1000), <<"__CURSOR">> => <<"c">>})),
                      E
                  end,
        Evs = [Journal(<<"Failed password for invalid user ", U/binary, " from 198.51.", (integer_to_binary(I))/binary,
                         ".20 port 4", (integer_to_binary(I))/binary, " ssh2">>, Now - 5000 + I)
               || I <- lists:seq(1, 5), U <- [<<"hermes">>, <<"claude">>]],
        ok = detect:events(Evs),
        _ = sys:get_state(detect_rules),
        tick(),
        Asked = reqs(),
        ?assertEqual(5, length([x || {<<"ssh">>, _, <<"campaign:dictionary:ssh:", _/binary>>} <- Asked]))
    after
        gen_server:stop(detect_rules)
    end.

%% A network of 8 or more attackers: its range at once, one request; never a proxy's range.
ranges() ->
    persistent_term:put({?MODULE, to}, self()),
    persistent_term:put({?MODULE, room}, 100),
    Now = erlang:system_time(millisecond),
    Scan = fun(Ip) -> [detect_campaign:observe(scan, #{<<"time">> => Now - 2000, <<"src_endpoint">> => #{<<"ip">> => Ip},
                                                       <<"dst_endpoint">> => #{<<"port">> => P}}, false) || P <- [23, 3389]] end,
    [Scan(<<"198.19.203.", (integer_to_binary(I))/binary>>) || I <- lists:seq(1, 9)],
    tick(),
    Asked = [{Ip, K} || {_, Ip, K} <- reqs(), binary:match(K, <<"198.19.203">>) =/= nomatch],
    ?assertEqual([{<<"198.19.203.0/24">>, <<"campaign:network:198.19.203.0/24">>}], Asked),
    %% grows: the range is not asked again, its members never one by one
    Scan(<<"198.19.203.200">>),
    tick(),
    ?assertEqual([], [x || {_, Ip, _} <- reqs(), binary:match(Ip, <<"198.19.203">>) =/= nomatch]),
    %% inside Cloudflare's range: neither the range nor the members
    [Scan(<<"162.158.7.", (integer_to_binary(I))/binary>>) || I <- lists:seq(1, 9)],
    tick(),
    ?assertEqual([], [x || {_, Ip, _} <- reqs(), binary:match(Ip, <<"162.158.">>) =/= nomatch]).
