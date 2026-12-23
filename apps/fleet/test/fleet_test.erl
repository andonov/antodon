%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% fleet_test.erl — several hosts seen together: an address blocked on one is
%% blocked on the others; evidence on two hosts; logins spread over three;
%% an office user mistyping on two is not an attacker. The controller in
%% shadow and act modes, a member down.
-module(fleet_test).
-include_lib("eunit/include/eunit.hrl").

-define(HOSTS, [<<"web1">>, <<"web2">>, <<"mail1">>, <<"bastion">>]).

att(Ip, Kinds) -> att(Ip, Kinds, []).
att(Ip, Kinds, Users) -> #{ip => Ip, kinds => Kinds, users => Users, last => 1}.

agg(Reports) -> lists:foldl(fun({H, R}, A) -> fleet:merge(A, H, R) end, fleet:new(), Reports).

decide_test() ->
    A = agg([{<<"web1">>, #{attackers => [att(<<"203.0.113.1">>, #{scan => 1}),          %% evidence, one host
                                          att(<<"203.0.113.2">>, #{web => 2}),           %% evidence, ...
                                          att(<<"203.0.113.3">>, #{weblogin => 4}),      %% logins spread ...
                                          att(<<"198.51.100.7">>, #{ssh => 2}, [<<"bob">>])],   %% a user mistyping
                            blocked => [<<"203.0.113.9">>]}},                           %% blocked here
             {<<"web2">>, #{attackers => [att(<<"203.0.113.2">>, #{scan => 1}),          %% ... and a second host
                                          att(<<"203.0.113.3">>, #{weblogin => 4})]}},
             {<<"mail1">>, #{attackers => [att(<<"203.0.113.3">>, #{mail => 3}, [<<"info">>, <<"sales">>, <<"hr">>, <<"admin">>, <<"x">>]),
                                           att(<<"198.51.100.7">>, #{mail => 1}, [<<"bob">>])]}}]),
    Gs = fleet:decide(A, ?HOSTS),
    ?assertEqual([{<<"203.0.113.2">>, evidence}, {<<"203.0.113.3">>, spread_logins}, {<<"203.0.113.9">>, blocked_elsewhere}],
                 [{Ip, W} || #{ip := Ip, why := W} <- Gs]),
    [#{on := On9, blocked_on := [<<"web1">>]}] = [G || #{ip := <<"203.0.113.9">>} = G <- Gs],
    ?assertEqual([<<"bastion">>, <<"mail1">>, <<"web2">>], lists:sort(On9)),
    %% blocked everywhere already: nothing to do
    Done = agg([{H, #{blocked => [<<"203.0.113.9">>]}} || H <- ?HOSTS]),
    ?assertEqual([], fleet:decide(Done, ?HOSTS)),
    %% logins on 3 hosts but one name and a few tries: a user, not an attack
    User = agg([{H, #{attackers => [att(<<"198.51.100.8">>, #{ssh => 2}, [<<"carol">>])]}} || H <- [<<"web1">>, <<"mail1">>, <<"bastion">>]]),
    ?assertEqual([], fleet:decide(User, ?HOSTS)),
    %% ... nor one mistyping 6 times on each of 6 servers (36 in the hour)
    Hs6 = [integer_to_binary(I) || I <- lists:seq(1, 6)],
    User6 = agg([{H, #{attackers => [att(<<"198.51.100.9">>, #{weblogin => 6}, [<<"dave">>])]}} || H <- Hs6]),
    ?assertEqual([], fleet:decide(User6, Hs6)),
    %% a brute force spread at 9 tries on each of 12 servers is
    Hs12 = [integer_to_binary(I) || I <- lists:seq(1, 12)],
    Bf = agg([{H, #{attackers => [att(<<"203.0.113.4">>, #{ssh => 9}, [<<"root">>])]}} || H <- Hs12]),
    [#{why := spread_logins}] = fleet:decide(Bf, Hs12).

%% -- the controller --------------------------------------------------------------------

ctl(Mode, Reports) ->
    case whereis(fleet_ctl) of undefined -> ok; Old -> gen_server:stop(Old) end,
    Me = self(),
    Members = [#{name => H, url => "http://" ++ binary_to_list(H)} || H <- ?HOSTS],
    Fetch = fun("http://" ++ H, _Tok, "/api/v1/system/report") ->
                case maps:find(list_to_binary(H), Reports) of
                    {ok, R} -> {ok, R};
                    error -> {error, econnrefused}
                end
            end,
    Send = fun(#{name := H}, Ip, Ttl, Reason) -> Me ! {sent, H, Ip, Ttl, Reason}, {ok, <<"executed">>} end,
    Set = fun(#{name := H}, Rule, Stage) -> Me ! {stage, H, Rule, Stage}, {ok, Stage} end,
    {ok, P} = fleet_ctl:start_link(#{members => Members, mode => Mode, fetch => Fetch, send => Send, set_stage => Set}),
    unlink(P),
    P.

sent() -> receive {sent, H, Ip, _, R} -> [{H, Ip, R} | sent()] after 50 -> [] end.

json_report(Attackers, Blocked) ->
    #{<<"attackers">> => [#{<<"ip">> => Ip, <<"kinds">> => K, <<"users">> => [], <<"last">> => 1} || {Ip, K} <- Attackers],
      <<"blocked">> => Blocked}.

controller_test() ->
    Reports = #{<<"web1">> => json_report([], [<<"203.0.113.9">>]),
                <<"web2">> => json_report([{<<"203.0.113.2">>, #{<<"scan">> => 1}}], []),
                <<"mail1">> => json_report([{<<"203.0.113.2">>, #{<<"web">> => 1}}], [])},
    %% shadow: what it would do, nothing sent; bastion does not answer
    P = ctl(shadow, Reports),
    #{decisions := Ds, members := Ms} = fleet_ctl:poll(),
    ?assertEqual([], sent()),
    ?assertEqual([{<<"203.0.113.2">>, evidence}, {<<"203.0.113.9">>, blocked_elsewhere}],
                 lists:sort([{Ip, W} || #{ip := Ip, why := W, mode := shadow} <- Ds])),
    [#{state := #{state := down}}] = [M || #{name := <<"bastion">>} = M <- Ms],
    gen_server:stop(P),
    %% act: each goal sent to each host that has not blocked it, once
    P2 = ctl(act, Reports),
    _ = fleet_ctl:poll(),
    Sent = lists:sort([{H, Ip} || {H, Ip, _} <- sent()]),
    ?assertEqual(lists:sort([{H, <<"203.0.113.9">>} || H <- [<<"web2">>, <<"mail1">>, <<"bastion">>]] ++
                            [{H, <<"203.0.113.2">>} || H <- ?HOSTS]), Sent),
    _ = fleet_ctl:poll(),
    ?assertEqual([], sent()),
    gen_server:stop(P2).

%% -- campaigns over every host's attempts ----------------------------------------------

catt(Ip, Kinds, Features) -> #{ip => Ip, kinds => Kinds, users => [], features => Features, first => 1000, last => 2000}.

campaigns_test() ->
    Now = 3000,
    Hs = [integer_to_binary(I) || I <- lists:seq(1, 8)],
    List = [<<"admin">>, <<"oracle">>, <<"test">>],
    %% one password list, 5 addresses, each on its own host with 3 tries: under every threshold there
    Dict = agg([{H, #{attackers => [catt(<<"192.0.2.", (integer_to_binary(I))/binary>>, #{ssh => 3}, #{ssh => List})]}}
                || {I, H} <- lists:zip(lists:seq(1, 5), lists:sublist(Hs, 5))]),
    Gs = fleet:decide(Dict, Hs, Now),
    ?assertEqual(5, length([G || #{why := campaign, campaign := <<"Coordinated SSH attack: 5 addresses", _/binary>>} = G <- Gs])),
    [#{on := On} | _] = Gs,
    ?assertEqual(8, length(On)),
    %% the same on one host: that host's own detection finds it
    One = agg([{<<"1">>, #{attackers => [catt(<<"192.0.2.", (integer_to_binary(I))/binary>>, #{ssh => 3}, #{ssh => List})
                                         || I <- lists:seq(1, 5)]}}]),
    ?assertEqual([], fleet:campaigns(One, Now)),
    %% 8 attackers of one /24, a probe each, over 8 hosts: the range at once
    Net = agg([{H, #{attackers => [catt(<<"198.18.7.", (integer_to_binary(I))/binary>>, #{scan => 1}, #{scan => [22]})]}}
               || {I, H} <- lists:zip(lists:seq(1, 8), Hs)]),
    ?assertMatch([#{ip := <<"198.18.7.0/24">>, why := campaign}],
                 [G || #{ip := <<"198.18.7.0/24">>} = G <- fleet:decide(Net, Hs, Now)]),
    %% 8 users of one office /24 mistyping on many hosts (4 SSH typos on one,
    %% 3 mail on another, 4 web on others): not a network campaign
    Office = agg([{H, #{attackers => [catt(<<"198.18.9.", (integer_to_binary(I))/binary>>, K, #{}) || I <- lists:seq(1, 8)]}}
                  || {H, K} <- lists:zip(Hs, [#{ssh => 4}, #{mail => 3}] ++ lists:duplicate(6, #{weblogin => 4}))]),
    ?assertEqual([], fleet:decide(Office, Hs, Now)),
    %% members seen more than 30 minutes ago are not asked for
    ?assertEqual([], [G || #{why := campaign} = G <- fleet:decide(Dict, Hs, 2000 + 1_800_001)]).

%% -- rolling a rule out ----------------------------------------------------------------

stages() -> lists:sort(receive_stages()).
receive_stages() -> receive {stage, H, _, St} -> [{H, St} | receive_stages()] after 50 -> [] end.

rollout_test() ->
    Rule = <<"antodon-new">>,
    Ev = fun(St, Hits, B) -> #{<<"id">> => Rule, <<"stage">> => St, <<"hits">> => Hits, <<"addresses">> => Hits,
                                <<"blocked_by_others">> => B} end,
    Reports = maps:from_list([{H, (json_report([], []))#{<<"rules">> => [Ev(<<"shadow">>, 10, 9)]}} || H <- ?HOSTS]),
    P = ctl(shadow, Reports),
    {ok, _} = fleet_ctl:rollout(Rule, shadow, [], <<"Anto">>),
    ?assertEqual(lists:sort([{H, <<"shadow">>} || H <- ?HOSTS]), stages()),
    _ = fleet_ctl:poll(),
    #{rollouts := [#{step := shadow, evidence := E}]} = fleet_ctl:status(),
    ?assertMatch(#{<<"web1">> := #{<<"hits">> := 10, <<"blocked_by_others">> := 9}}, E),
    %% a canary: active on web1 only
    {ok, #{results := #{<<"web1">> := <<"active">>, <<"web2">> := <<"shadow">>}}} =
        fleet_ctl:rollout(Rule, canary, [<<"web1">>], <<"Anto">>),
    ?assertEqual(lists:sort([{<<"web1">>, <<"active">>} | [{H, <<"shadow">>} || H <- ?HOSTS -- [<<"web1">>]]]), stages()),
    {error, <<"a canary step names", _/binary>>} = fleet_ctl:rollout(Rule, canary, [], <<"Anto">>),
    {error, <<"a canary leaves", _/binary>>} = fleet_ctl:rollout(Rule, canary, ?HOSTS, <<"Anto">>),
    {error, <<"not members: db9">>} = fleet_ctl:rollout(Rule, canary, [<<"db9">>], <<"Anto">>),
    ?assertEqual([], stages()),
    {ok, _} = fleet_ctl:rollout(Rule, active, [], <<"Anto">>),
    ?assertEqual(lists:sort([{H, <<"active">>} || H <- ?HOSTS]), stages()),
    gen_server:stop(P).

%% -- the weakest member -----------------------------------------------------------------

outliers_test() ->
    Web = #{<<"ssh:passwordauthentication">> => <<"no">>, <<"ssh:permitrootlogin">> => <<"prohibit-password">>,
            <<"updates:unattended">> => <<"1">>, <<"port:v4:tcp/443">> => <<"exposed">>},
    Facts = #{<<"web1">> => Web, <<"web2">> => Web,
              <<"web3">> => Web#{<<"ssh:passwordauthentication">> => <<"yes">>, <<"updates:unattended">> => <<"0">>,
                                 <<"port:v4:tcp/8080">> => <<"exposed">>},
              <<"db1">> => Web#{<<"ssh:passwordauthentication">> => <<"yes">>},
              <<"db2">> => Web},
    Tiers = #{<<"web1">> => <<"web">>, <<"web2">> => <<"web">>, <<"web3">> => <<"web">>,
              <<"db1">> => <<"db">>, <<"db2">> => <<"db">>},
    ?assertEqual([{<<"web3">>, <<"ssh:passwordauthentication">>, 4}, {<<"web3">>, <<"updates:unattended">>, 3}],
                 [{H, K, S} || #{host := H, key := K, severity := S} <- fleet:outliers(Facts, Tiers)]),
    [#{title := <<"web3: SSH setting changed: passwordauthentication, unlike the other web hosts">>} | _] =
        fleet:outliers(Facts, Tiers),
    %% a stricter member is not an outlier
    ?assertEqual([], fleet:outliers(Facts#{<<"web3">> => Web#{<<"ssh:permitrootlogin">> => <<"no">>}}, Tiers)).
