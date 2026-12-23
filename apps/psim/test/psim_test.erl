%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% psim_test.erl — the protection simulation: the same seed gives the same
%% run; the guards keep the administrator and a signed-in user from being
%% blocked; the kill switch blocks nothing; protection beats none.
-module(psim_test).
-include_lib("eunit/include/eunit.hrl").

-define(S, 1_000_000_000).

%% -- pure parts -------------------------------------------------------------------

in_net_test() ->
    ?assert(psim_rules:in_net(<<"10.20.0.5">>, <<"10.20.0.0/24">>)),
    ?assertNot(psim_rules:in_net(<<"10.20.1.5">>, <<"10.20.0.0/24">>)),
    ?assert(psim_rules:in_net(<<"10.20.1.5">>, <<"10.20.0.0/16">>)),
    ?assertNot(psim_rules:in_net(<<"not an address">>, <<"10.20.0.0/16">>)).

guards_test() ->
    P = psim_rules:default_policy(),
    Req = #{type => block_ip, payload => #{src => <<"x">>, hours => 24}, deadline_sim_ns => 0},
    Check = fun(Src, St, Pol) ->
                {ok, Args} = psim_rules:schema(Req#{payload := #{src => Src, hours => 24}}, Pol),
                element(1, psim_rules:checks(Req, St, Args, Pol))
            end,
    ?assertEqual([], Check(<<"198.18.0.1">>, #{sessions => [], recent => 0}, P)),
    ?assertEqual([never_block], Check(<<"10.20.0.9">>, #{sessions => [], recent => 0}, P)),
    ?assertEqual([owner_session], Check(<<"198.51.100.77">>, #{sessions => [<<"198.51.100.77">>], recent => 0}, P)),
    ?assertEqual([rate_guard], Check(<<"198.18.0.1">>, #{sessions => [], recent => 120}, P)),
    ?assertEqual([kill_switch], Check(<<"198.18.0.1">>, #{sessions => [], recent => 0}, P#{kill_switch := true})),
    ?assertEqual({error, [malformed]}, psim_rules:schema(#{type => block_ip, payload => #{}}, P)).

system_test() ->
    #{entities := Es, sites := [<<"site-1">>, <<"site-2">>]} = psim_system:build(enterprise, 2),
    ?assertEqual(924, length(Es)),
    %% every address once
    Addrs = [A || #{addr := A} <- Es],
    ?assertEqual(length(Addrs), length(lists:usort(Addrs))),
    %% the same seed, the same system; another seed, other weak components
    ?assertEqual(psim_system:build(smb, 1, 7), psim_system:build(smb, 1, 7)),
    Weak = fun(Seed) -> [Id || #{id := Id, weak := true} <- maps:get(entities, psim_system:build(enterprise, 1, Seed))] end,
    ?assertNotEqual(Weak(1), Weak(2)).

counts_test() ->
    %% a rate: 1/s over 10 s is 10 events, whatever the window's cut
    C = #{id => <<"c">>, type => brute, from => 0, to => 100 * ?S, rate => 1.0},
    ?assertEqual(10, psim_scenario:count(C, <<"s">>, <<"e">>, 0, 10 * ?S)),
    ?assertEqual(0, psim_scenario:count(C, <<"s">>, <<"e">>, 200 * ?S, 210 * ?S)),
    %% once per target: exactly once over the campaign, in steps
    Scan = #{id => <<"scan">>, type => scan, from => 0, to => 600 * ?S},
    ?assertEqual(1, lists:sum([psim_scenario:count(Scan, <<"s">>, <<"e">>, T * ?S, (T + 5) * ?S)
                               || T <- lists:seq(0, 595, 5)])),
    %% periodic: every 120 s over 600 s is 5
    Sp = #{id => <<"sp">>, type => spray, from => 0, to => 600 * ?S, period => 120 * ?S},
    ?assertEqual(5, lists:sum([psim_scenario:count(Sp, <<"s">>, <<"e">>, T * ?S, (T + 5) * ?S)
                               || T <- lists:seq(0, 595, 5)])).

%% -- phase 2: full eagent owners ----------------------------------------------------

choose_test() ->
    #{entities := Es} = psim_system:build(smb, 1),
    Full = fun(Mode) -> [Id || #{id := Id, full_owner := true} <- psim_eagent:choose(Mode, Es)] end,
    ?assertEqual([], Full(none)),
    ?assertEqual(30, length(Full(all))),
    %% critical: internet-facing (firewall, 2 web, mail, VPN, DNS, the bastion) and the database
    ?assertEqual(8, length(Full(critical))),
    %% N: the critical ones first
    ?assertEqual(lists:sublist(Full(critical), 3), Full(3)),
    ?assertEqual(10, length(Full(10))).

owner_profile_test() ->
    #{metrics := Ms, name := <<"Component c1">>} = psim_entity:profile(#{id => <<"c1">>, kind => web}),
    ?assert(lists:all(fun(#{<<"name">> := _, <<"max">> := M}) -> is_number(M) end, Ms)),
    %% readings only where a full owner is
    ?assertEqual(#{}, psim_entity:readings(#{}, #{full => false})),
    R = psim_entity:readings(#{}, #{full => true, now => 120 * ?S, suspects => #{<<"a">> => 1}, block_times => [],
                                    compromised => undefined, c2_contacts => 0,
                                    w => #{{auth_same, <<"a">>} => [{100 * ?S, 7}, {30 * ?S, 50}],
                                           {request, <<"b">>} => [{110 * ?S, 600}]}}),
    %% the last minute only: the 50 at 30 s are older
    ?assertMatch(#{<<"auth_failures_per_min">> := 7, <<"requests_per_s">> := 10.0, <<"suspect_sources">> := 1,
                   <<"compromised">> := 0}, R),
    ?assertEqual({command, block_ip, #{src => <<"1.2.3.4">>, hours => 24}},
                 psim_entity:api_command(<<"c1">>, #{<<"type">> => <<"block_ip">>, <<"src">> => <<"1.2.3.4">>}, #{})).

%% -- runs -------------------------------------------------------------------------

run(Opts) -> psim_run:run(maps:merge(#{profile => smb, scale => 1, duration_s => 3600, step_s => 5,
                                       partitions => 4}, Opts)).

runs_test_() ->
    [{"the same seed gives the same run", {timeout, 300, fun same_seed/0}},
     {"the guards: no legitimate source is blocked", {timeout, 300, fun legit_never_blocked/0}},
     {"the kill switch blocks nothing", {timeout, 300, fun kill_switch/0}},
     {"protection compromises fewer than none", {timeout, 300, fun protection_helps/0}},
     {"full eagent owners attach and get readings", {timeout, 300, fun full_owners/0}}].

same_seed() ->
    A = run(#{seed => 3}), B = run(#{seed => 3}),
    ?assertEqual(maps:get(outcome, A), maps:get(outcome, B)),
    ?assertEqual(maps:get(campaigns, A), maps:get(campaigns, B)).

legit_never_blocked() ->
    #{outcome := #{false_blocks := #{local := [], perimeter := []}, refusals := Rf}} = run(#{seed => 1}),
    %% the administrator's lock-out (never-block network) and the remote worker's (signed in)
    ?assert(maps:get(never_block, Rf, 0) >= 1),
    ?assert(maps:get(owner_session, Rf, 0) >= 1).

kill_switch() ->
    #{outcome := #{perimeter_blocks := 0, refusals := Rf}, campaigns := Cs} = run(#{kill_switch => true}),
    ?assert(maps:get(kill_switch, Rf) > 0),
    ?assertEqual([0], lists:usort([maps:get(blocked, C) || C <- Cs])).

protection_helps() ->
    Opts = #{profile => enterprise, duration_s => 2400, seed => 1},
    #{outcome := #{compromised := With}} = run(Opts),
    %% without protection nothing is blocked whatever is detected: the model's
    %% detection is enough there (the real engine reads every line of 92
    %% compromised components attacking the rest: minutes)
    #{outcome := #{compromised := Without}} = run(Opts#{kill_switch => true, detection => model}),
    ?assert(Without > 0),
    ?assert(With < Without).

%% Not paced (eagent's monitor needs real minutes: tools/sim.sh runs those):
%% the owners are attached, readings reach eagent's metrics, nothing is refused.
full_owners() ->
    Dir = filename:join(os:getenv("TMPDIR", "/tmp"), "psim-test-" ++ integer_to_list(erlang:unique_integer([positive]))),
    try
        #{eagent := E} = run(#{full_owners => critical, speed => 1000.0, duration_s => 600, data_dir => Dir}),
        ?assertMatch(#{owners := 8, groups := 1}, E),
        ?assertEqual(0, ese_eagent:rejected())
    after
        os:cmd("rm -rf " ++ Dir)
    end.
