%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% psim_scenario.erl — what happens to the protected system during a run:
%% attack campaigns and legitimate traffic that looks like them.
%%
%% Everything is a function of the seed, the system and the times: the same
%% run gives the same traffic. Each entity asks, at every step, how much of
%% each campaign that targets it reaches it in the step's window (count/5);
%% nothing is sent between processes.
%%
%% A campaign:
%%   id, type          brute | slow_brute | spray | exploit | scan | flood |
%%                     lateral | c2 | legit
%%   event             what the component's logs see: auth_same (failed logins,
%%                     one account), auth_distinct (one try per account), exploit,
%%                     probe, request, beacon (an outbound connection)
%%   from, to          simulation time (ns)
%%   sources           the addresses it comes from (lateral: compromised hosts)
%%   kinds, exposure   which components it targets (sites: all or a list)
%%   rate              events per source per target and second; or
%%   period            one event every period (spray, legit) or once (scan)
%%   crack_after       events that reach a weak (vulnerable) component before
%%                     it is compromised; undefined: it never is
%%   legit             legitimate traffic: blocking it is a false positive
%%
%% The default scenario (default/3), as fractions of the run's duration D:
%%   scan        0.02–0.15 D  100 sources, each probes every internet-facing component once
%%   brute       0.05–0.30 D  3 sources, 1 failed login/s on bastions, mail, VPN
%%   slow_brute  0.10–0.90 D  1 source, one try every 5 s on bastions (under a per-minute rule)
%%   spray       0.20–0.60 D  40 sources, one account every 2 min on mail, VPN, web
%%   exploit     0.30–0.50 D  5 sources, an exploit every 5 s on web
%%   flood       0.60–0.75 D  200 sources, 10 requests/s each on web (2,000/s: twice a server's capacity)
%%   lateral     after a compromise (+5 min): 2 tries/s from the compromised host to the
%%               site's internal servers and workstations
%%   c2          a compromised host calls 203.0.113.66 every minute (a known indicator)
%% and the legitimate traffic: an office NAT and 50 users mistyping now and then; the
%% administrator locked out (30 failures in a minute, from 10.20.0.5, on a server
%% where they are signed in); a remote worker the same on site 1's VPN.
-module(psim_scenario).

-export([default/3, install/1, campaign/1, campaigns/0, targeting/1, active/3, sources/3, count/5,
         c2/0, legit_source/1]).

-define(S, 1_000_000_000).
-define(KEY, {?MODULE, campaigns}).

%% The default scenario for a system (psim_system:build/2), a seed and a duration (s).
-spec default(map(), integer(), pos_integer()) -> [map()].
default(#{sites := Sites}, Seed, DurationS) ->
    D = DurationS * ?S,
    At = fun(F) -> round(F * D) end,
    Src = fun(Cid, N) -> [attacker(Seed, Cid, I) || I <- lists:seq(1, N)] end,
    Site1 = hd(Sites),
    [#{id => <<"scan">>, type => scan, event => probe, from => At(0.02), to => At(0.15),
       sources => Src(<<"scan">>, 100), kinds => all, exposure => internet},
     #{id => <<"brute">>, type => brute, event => auth_same, from => At(0.05), to => At(0.30),
       sources => Src(<<"brute">>, 3), kinds => [linux, mail, vpn], exposure => internet,
       rate => 1.0, crack_after => 400},
     #{id => <<"slow_brute">>, type => slow_brute, event => auth_same, from => At(0.10), to => At(0.90),
       sources => Src(<<"slow_brute">>, 1), kinds => [linux], exposure => internet,
       rate => 0.2, crack_after => 600},
     #{id => <<"spray">>, type => spray, event => auth_distinct, from => At(0.20), to => At(0.60),
       sources => Src(<<"spray">>, 40), kinds => [mail, vpn, web], exposure => internet,
       period => 120 * ?S, crack_after => 40},
     #{id => <<"exploit">>, type => exploit, event => exploit, from => At(0.30), to => At(0.50),
       sources => Src(<<"exploit">>, 5), kinds => [web], exposure => internet,
       rate => 0.2, crack_after => 5},
     #{id => <<"flood">>, type => flood, event => request, from => At(0.60), to => At(0.75),
       sources => Src(<<"flood">>, 200), kinds => [web], exposure => internet, rate => 10.0},
     #{id => <<"lateral">>, type => lateral, event => auth_same, from => 0, to => D,
       sources => compromised, kinds => [linux, db, ws], exposure => internal, delay => 300 * ?S,
       rate => 2.0, crack_after => 300},
     #{id => <<"c2">>, type => c2, event => beacon, from => 0, to => D, dst => <<"203.0.113.66">>,
       period => 60 * ?S, ioc_known => true, sources => [], kinds => [], exposure => any},
     %% legitimate traffic
     #{id => <<"office_nat">>, type => legit, event => auth_same, from => 0, to => D, legit => true,
       sources => [<<"198.51.100.10">>], kinds => [mail, vpn, web], exposure => internet,
       rate => 12 / 3600},
     #{id => <<"users">>, type => legit, event => auth_same, from => 0, to => D, legit => true,
       sources => [iolist_to_binary(["198.51.100.", integer_to_binary(100 + I)]) || I <- lists:seq(1, 50)],
       kinds => [mail, vpn, web, linux], exposure => internet, rate => 2 / 3600},
     #{id => <<"admin_lockout">>, type => legit, event => auth_same, from => At(0.40), to => At(0.40) + 60 * ?S,
       legit => true, sources => [<<"10.20.0.5">>], kinds => [linux], exposure => any,
       only => [<<Site1/binary, "-linux-2">>], rate => 0.5},
     #{id => <<"remote_worker">>, type => legit, event => auth_same, from => At(0.45), to => At(0.45) + 60 * ?S,
       legit => true, sources => [<<"198.51.100.77">>], kinds => [vpn], exposure => any,
       only => [<<Site1/binary, "-vpn-1">>], rate => 0.5}].

%% The campaigns every entity reads (persistent_term: read often, written once a run).
-spec install([map()]) -> ok.
install(Campaigns) ->
    persistent_term:put(?KEY, maps:from_list([{maps:get(id, C), C} || C <- Campaigns])).

campaigns() -> persistent_term:get(?KEY).
campaign(Cid) -> maps:get(Cid, campaigns()).

c2() ->
    case [C || #{type := c2} = C <- maps:values(campaigns())] of
        [C | _] -> C;
        [] -> undefined
    end.

legit_source(Src) ->
    %% a range (a range block) holding a legitimate source is a false block too
    Match = case binary:match(Src, <<"/">>) of
        nomatch -> fun(S) -> S =:= Src end;
        _ -> fun(S) -> psim_rules:in_net(S, Src) end
    end,
    lists:any(fun(#{legit := true, sources := Ss}) when is_list(Ss) -> lists:any(Match, Ss);
                 (_) -> false end, maps:values(campaigns())).

%% The campaigns that target this entity (c2 is the entity's own doing, not a target).
-spec targeting(map()) -> [binary()].
targeting(#{id := Id, kind := Kind, exposure := Exp}) ->
    lists:sort([Cid || {Cid, C} <- maps:to_list(campaigns()), maps:get(type, C) =/= c2,
                       kinds_ok(maps:get(kinds, C), Kind), exposure_ok(maps:get(exposure, C), Exp),
                       only_ok(maps:get(only, C, all), Id)]).

kinds_ok(all, _) -> true;
kinds_ok(Ks, K) -> lists:member(K, Ks).

exposure_ok(any, _) -> true;
exposure_ok(E, E) -> true;
exposure_ok(_, _) -> false.

only_ok(all, _) -> true;
only_ok(Ids, Id) -> lists:member(Id, Ids).

active(#{from := F, to := T}, From, To) -> F < To andalso T > From.

%% The sources of a campaign at this entity now. Lateral: the hosts of the
%% entity's site compromised at least `delay` before the window starts (so a
%% compromise in this step is seen from a later one, whatever the order).
-spec sources(map(), map(), integer()) -> [binary()].
sources(#{sources := compromised, delay := Delay}, #{site := Site, addr := Own}, From) ->
    %% psim_compromised: a bag of {Site, Addr, Since}, written by psim_entity
    [A || {_, A, Since} <- ets:lookup(psim_compromised, Site), A =/= Own, Since + Delay =< From];
sources(#{sources := Ss}, _, _) -> Ss.

%% Events of campaign C from Src that reach entity Id in [From, To).
-spec count(map(), binary(), binary(), integer(), integer()) -> non_neg_integer().
count(#{from := CF, to := CT} = C, Src, Id, From, To) ->
    F = max(From, CF), T = min(To, CT),
    case T > F of
        false -> 0;
        true -> count1(C, Src, Id, F, T)
    end.

count1(#{type := scan, id := Cid, from := CF, to := CT}, Src, Id, F, T) ->
    %% once per target, at a time of its own within the campaign
    At = CF + erlang:phash2({Cid, Src, Id}, max(1, (CT - CF) div ?S)) * ?S,
    case At >= F andalso At < T of true -> 1; false -> 0 end;
count1(#{period := P, id := Cid}, Src, Id, F, T) ->
    Phase = erlang:phash2({Cid, Src, Id}, max(1, P div ?S)) * ?S,
    periodic(Phase, P, F, T);
count1(#{rate := R, id := Cid}, Src, Id, F, T) ->
    Exp = R * (T - F) / ?S,
    Whole = trunc(Exp),
    U = erlang:phash2({Cid, Src, Id, F}, 1_000_000) / 1_000_000,
    Whole + case Exp - Whole > U of true -> 1; false -> 0 end.

%% times Phase + k * P (k >= 0) in [F, T)
periodic(Phase, P, F, T) ->
    First = case F =< Phase of true -> 0; false -> (F - Phase + P - 1) div P end,
    Last = case T - 1 < Phase of true -> -1; false -> (T - 1 - Phase) div P end,
    max(0, Last - First + 1).

%% An attacker's address: in 198.18.0.0/15 (benchmarking addresses), by seed and campaign
attacker(Seed, Cid, I) ->
    H = erlang:phash2({Seed, Cid, I}, 1 bsl 17),
    iolist_to_binary(["198.", integer_to_binary(18 + (H bsr 16)), ".", integer_to_binary((H bsr 8) band 255), ".",
                      integer_to_binary(max(1, H band 255))]).
