%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% fleet.erl — what several protected hosts see together, and what to do
%% about it (docs/design/ese-system-protection.md, step 2). Pure: the live
%% controller (fleet_ctl) and the protection simulation (psim) run it alike.
%%
%% Each host reports its attackers of the last hour (detect_campaign:
%% attackers/0: the kinds of attack with their counts, the user names, when
%% last) and what it blocked. merge/3 puts the reports together per address;
%% decide/2 says which addresses to block on every host:
%%
%%   blocked_elsewhere  a host blocked it (its own detection decided): the
%%                      others block it too, before it reaches them
%%   evidence           attack-grade evidence (a closed port probed, a web
%%                      attack path) on at least 2 hosts, each under that
%%                      host's own thresholds
%%   spread_logins      failed logins (SSH, mail, web, a VPN packet without
%%                      the key: a user's stale config sends those too, to
%%                      each VPN server they know) on at least 3 hosts,
%%                      with at least 5 user names (a spray) or 100 attempts
%%                      in the hour (a brute force spread over the servers).
%%                      A user mistyping their one name on many servers is
%%                      not (the simulation's users reach 30 attempts on 15
%%                      servers; web logins carry no name, so names alone
%%                      cannot tell them apart from a brute force below 100).
%%
%% And the coordinated campaigns of detect_campaign (dictionary, network,
%% multi; evaluate/2, pure) over every host's attempts together, kept when
%% their members were seen on at least 2 hosts (each host finds its own):
%%
%%   campaign           a member of such a campaign (at least 2 attempts,
%%                      seen in the last 30 minutes); a network campaign of
%%                      8 attackers or more: its range, at once. Here a
%%                      network's members need attack-grade evidence (a probe,
%%                      an attack path), not login volume: an office's users,
%%                      each mistyping 10 times on a different server, are 4
%%                      "attackers" of one /24 over the fleet, never on one
%%                      host (found in the protection simulation)
%%
%% Surges are not looked for here: they need two hours of history per kind,
%% which the reports (the last hour) do not carry.
%%
%% A goal is #{ip (an address or a range), why, hosts (where it was seen),
%% on (the hosts that still have to block it); a campaign's: campaign (its
%% title)}. The controller sends it to each host as a request of
%% its own (origin system): the host's policy, never-block list, proxies and
%% lock-out protection decide there, as for its own detections.
-module(fleet).

-export([new/0, merge/3, decide/2, decide/3, campaigns/2, evidence_kinds/0, outliers/2]).

-define(CREDENTIAL, [ssh, mail, weblogin, vpn]).
-define(RANGE_MIN, 8).              %% as detect_campaign's
-define(FRESH_MS, 1_800_000).
-define(MAX_FEATURES, 32).

%% Kinds of attempt that are attack-grade evidence by themselves, on any host.
evidence_kinds() -> [scan, web].

%% #{Ip => #{hosts => #{Host => #{kinds, users, last}}, blocked_on => [Host]}}
new() -> #{}.

%% Report: #{attackers => [#{ip, kinds, users, last}], blocked => [Ip]} from Host.
-spec merge(map(), binary(), map()) -> map().
merge(Agg0, Host, Report) ->
    Agg1 = lists:foldl(
             fun(#{ip := Ip} = A, Acc) ->
                 E = maps:get(Ip, Acc, #{hosts => #{}, blocked_on => []}),
                 Acc#{Ip => E#{hosts := (maps:get(hosts, E))#{Host => maps:with([kinds, users, features, first, last], A)}}}
             end, Agg0, maps:get(attackers, Report, [])),
    lists:foldl(fun(Ip, Acc) ->
                    E = maps:get(Ip, Acc, #{hosts => #{}, blocked_on => []}),
                    Acc#{Ip => E#{blocked_on := lists:usort([Host | maps:get(blocked_on, E)])}}
                end, Agg1, maps:get(blocked, Report, [])).

%% Hosts: every host of the fleet. [Goal]
-spec decide(map(), [binary()]) -> [map()].
decide(Agg, Hosts) ->
    [Goal || {Ip, E} <- lists:sort(maps:to_list(Agg)), Goal <- [goal(Ip, E, Hosts)], Goal =/= none].

%% With the campaigns over all the hosts' attempts (Now: ms).
-spec decide(map(), [binary()], integer()) -> [map()].
decide(Agg, Hosts, Now) ->
    Own = decide(Agg, Hosts),
    Have = maps:from_list([{Ip, true} || #{ip := Ip} <- Own]),
    Own ++ [G#{on => [H || H <- Hosts, not lists:member(H, maps:get(blocked_on, G))]}
            || #{ip := Ip} = G <- campaigns(Agg, Now), not maps:is_key(Ip, Have),
               [H || H <- Hosts, not lists:member(H, maps:get(blocked_on, G))] =/= []].

%% The campaigns spread over at least 2 hosts, as goals (without on).
-spec campaigns(map(), integer()) -> [map()].
campaigns(Agg, Now) ->
    {Cs, W} = detect_campaign:evaluate(window(Agg), Now),
    Ips = maps:get(ips, W),
    lists:append([campaign_goals(C, Agg, Ips, Now) || C0 <- Cs, C <- [evidenced(C0, Ips)], spread(C, Agg)]).

evidenced(#{type := <<"network">>, members := Ms} = C, Ips) ->
    case [M || {Ip, _} = M <- Ms, lists:any(fun(K) -> maps:get(K, maps:get(kinds, maps:get(Ip, Ips)), 0) > 0 end,
                                          evidence_kinds())] of
        Ev when length(Ev) >= 4 -> C#{members := Ev};
        _ -> C#{members := []}
    end;
evidenced(C, _) -> C.

spread(#{members := []}, _) -> false;

spread(#{members := Ms}, Agg) ->
    length(lists:usort(lists:append([maps:keys(maps:get(hosts, maps:get(Ip, Agg))) || {Ip, _} <- Ms]))) >= 2.

campaign_goals(#{type := <<"network">>, key := <<"campaign:network:", Range/binary>>, title := T, members := Ms}, Agg, _, _)
  when length(Ms) >= ?RANGE_MIN ->
    [#{ip => Range, why => campaign, campaign => T, hosts => hosts_of(Ms, Agg), blocked_on => []}];
campaign_goals(#{title := T, members := Ms, min_attempts := Min}, Agg, Ips, Now) ->
    [#{ip => Ip, why => campaign, campaign => T, hosts => hosts_of([M], Agg),
       blocked_on => maps:get(blocked_on, maps:get(Ip, Agg))}
     || {Ip, N} = M <- Ms, N >= Min, maps:get(last, maps:get(Ip, Ips)) > Now - ?FRESH_MS].

hosts_of(Ms, Agg) -> lists:usort(lists:append([maps:keys(maps:get(hosts, maps:get(Ip, Agg))) || {Ip, _} <- Ms])).

%% detect_campaign's window, of every host's attempts together. Failed logins
%% count as on the one host with the most of them, not summed over the hosts
%% nor per kind: detect_campaign's "10 is an attacker" is per host, and a
%% user mistyping on 15 servers adds up to more (the simulation's office /24
%% was a network campaign: 5 SSH, 3 mail and 4 web typos on different hosts).
%% A spread brute force is spread_logins'. Probes and attack paths add up.
window(Agg) ->
    Ips = maps:fold(
            fun(Ip, #{hosts := Hs}, Acc) when map_size(Hs) > 0 ->
                    As = maps:values(Hs),
                    Acc#{Ip => #{first => lists:min([maps:get(first, A, maps:get(last, A, 0)) || A <- As]),
                                 last => lists:max([maps:get(last, A, 0) || A <- As]),
                                 kinds => kinds(As),
                                 features => lists:foldl(fun(A, F) -> maps:merge_with(fun(_, X, Y) -> lists:sublist(lists:usort(X ++ Y), ?MAX_FEATURES) end,
                                                                                    F, maps:get(features, A, #{})) end, #{}, As)}};
               (_, _, Acc) -> Acc
            end, #{}, Agg),
    #{ips => Ips, slots => #{}, since => #{}}.

goal(Ip, #{hosts := Seen, blocked_on := Blocked}, Hosts) ->
    Why = why(Seen, Blocked),
    On = [H || H <- Hosts, not lists:member(H, Blocked)],
    case {Why, On} of
        {none, _} -> none;
        {_, []} -> none;
        _ -> #{ip => Ip, why => Why, hosts => lists:sort(maps:keys(Seen)), blocked_on => Blocked, on => On}
    end.

why(_Seen, Blocked) when Blocked =/= [] ->
    blocked_elsewhere;
why(Seen, []) ->
    Evidence = [H || {H, #{kinds := K}} <- maps:to_list(Seen),
                     lists:any(fun(Kd) -> maps:get(Kd, K, 0) > 0 end, evidence_kinds())],
    Cred = [{H, A} || {H, A} <- maps:to_list(Seen), credentials(A) > 0],
    Users = lists:usort(lists:append([maps:get(users, A, []) || {_, A} <- Cred])),
    Attempts = lists:sum([credentials(A) || {_, A} <- Cred]),
    if
        length(Evidence) >= 2 -> evidence;
        length(Cred) >= 3 andalso (length(Users) >= 5 orelse Attempts >= 100) -> spread_logins;
        true -> none
    end.

credentials(#{kinds := K}) -> lists:sum([maps:get(C, K, 0) || C <- ?CREDENTIAL]).

kinds(As) ->
    Ks = [maps:get(kinds, A, #{}) || A <- As],
    Other = lists:foldl(fun(K, Acc) -> maps:merge_with(fun(_, X, Y) -> X + Y end, Acc, maps:without(?CREDENTIAL, K)) end, #{}, Ks),
    {_, Logins} = lists:max([{0, #{}} | [{lists:sum(maps:values(L)), L} || K <- Ks, L <- [maps:with(?CREDENTIAL, K)]]]),
    maps:merge(Other, Logins).

%% -- the weakest member (posture) ----------------------------------------------------------

%% A tier's members against its majority: Facts #{Host => #{Key => Value}}
%% (each host's posture), Tiers #{Host => Tier}. Compared: what should be
%% alike within a tier (SSH's settings, automatic updates, the kernel's
%% network settings), not ports, containers or accounts, which differ by
%% role. A tier needs 3 members with facts; a value is its usual one when
%% more than half hold it. A member whose value weakens it against the
%% usual (posture_facts:diff, severity 3 or more) is an outlier:
%% [#{host, tier, key, value, usual, severity, component, title}].
-spec outliers(map(), map()) -> [map()].
outliers(Facts, Tiers) ->
    ByTier = maps:groups_from_list(fun(H) -> maps:get(H, Tiers) end,
                                   [H || H <- maps:keys(Facts), maps:get(H, Tiers, null) =/= null]),
    Os = lists:append([tier_outliers(T, Hs, Facts) || {T, Hs} <- maps:to_list(ByTier), length(Hs) >= 3]),
    [O || {_, O} <- lists:sort([{{H, K}, O} || #{host := H, key := K} = O <- Os])].

tier_outliers(Tier, Hosts, Facts) ->
    Keys = lists:usort([K || H <- Hosts, K <- maps:keys(maps:get(H, Facts)), compared(K)]),
    lists:append([key_outliers(Tier, K, [{H, maps:get(K, maps:get(H, Facts), undefined)} || H <- Hosts]) || K <- Keys]).

key_outliers(Tier, K, Vals) ->
    Counts = maps:groups_from_list(fun({_, V}) -> V end, Vals),
    case lists:reverse(lists:sort([{length(L), V} || {V, L} <- maps:to_list(Counts)])) of
        [{N, Usual} | _] when N * 2 > length(Vals), Usual =/= undefined ->
            [#{host => H, tier => Tier, key => K, value => null_if(V), usual => Usual, severity => Sev,
               component => C, title => iolist_to_binary([H, <<": ">>, T, <<", unlike the other ">>, Tier, <<" hosts">>])}
             || {H, V} <- Vals, V =/= Usual, V =/= undefined,
                #{severity := Sev, component := C, title := T} <- posture_facts:diff(#{K => Usual}, #{K => V}),
                Sev >= 3];
        _ -> []
    end.

compared(<<"ssh:", _/binary>>) -> true;
compared(<<"updates:", _/binary>>) -> true;
compared(<<"sysctl:", _/binary>>) -> true;
compared(_) -> false.

null_if(undefined) -> null;
null_if(V) -> V.
