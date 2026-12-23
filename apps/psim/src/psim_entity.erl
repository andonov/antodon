%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% psim_entity.erl — one component of the protected system (a web server, a
%% mail server, a workstation ...) as an eSE entity, and what its owner agent
%% does about it: Antodon R0's detection and response, without a model.
%%
%% Every step (advance/3) the component receives the scenario's traffic for
%% the step's window (psim_scenario:count/5), minus what its own blocks and
%% its site's perimeter drop. Its logs feed the detection rules, as Antodon's
%% rules would see them:
%%
%%   auth_same      >= 20 failed logins from one source in 60 s   brute force   block 24 h
%%   auth_distinct  >= 10 accounts tried by one source in 10 min  spray         block 24 h
%%   exploit        >= 3 exploit requests from one source in 60 s exploit       block 24 h
%%   request        >= 600 requests from one source in 60 s       flood         block 1 h
%%   probe          >= 20 probes from one source in 60 s          port scan     block 24 h
%%   beacon         an outbound connection to a known indicator   c2            block out 24 h
%%
%% A detection proposes a block (step_actions/2); eSE's Safety Validator
%% decides it with Antodon's guards (psim_rules). A source with weaker signs
%% (one probe, an exploit, a tried account, 5 failed logins) is a suspect: it
%% goes to the site's manager in the component's report, so the system can
%% see one source at many components (psim_run's coordinator).
%%
%% What the attacks achieve: a weak component is compromised once
%% crack_after of a campaign's events have reached it (a vulnerable web
%% server for exploits); a compromised one is a lateral source for its site
%% and calls its C2. A web server is out of service in a step whose requests
%% exceed its capacity (1,000/s).
%%
%% outcome: per campaign, when its traffic first reached this component (or its
%% site's firewall), when it was detected, blocked (the first of its sources;
%% perimeter: by the site's firewall), and the compromise.
-module(psim_entity).
-behaviour(ese_entity).
-behaviour(ese_agent).

-export([init/1, telemetry/2, fault/2, limits/1, severity/1, valid/1, actions/0, validator_state/1,
         start_action/5, hold/1, advance/3, step_actions/2, report/2, summary/1, physics_state/1,
         limit_defaults/0, aggregate0/0, aggregate_merge/2, cluster_goal/2, procedures/0, plural/0,
         action_rejected/4, validator_state/3, validator_route/0, incident_prompt/2, incident_rules/1]).
-export([profile/1, readings/2, api_command/3]).

-define(S, 1_000_000_000).
-define(HOUR, 3600 * ?S).
-define(PROC, <<"antodon-r0-response">>).
-define(SUSPECT_NS, 600 * ?S).
-define(REFUSED_NS, 600 * ?S).
-define(WEB_CAPACITY, 1000).
-define(MAX_SUSPECTS, 200).       %% per report (a manager's aggregate stays bounded)

%% event => {window, threshold, block hours, finding}
rule(auth_same)     -> {60 * ?S, 20, 24, brute_force};
rule(auth_distinct) -> {600 * ?S, 10, 24, spray};
rule(exploit)       -> {60 * ?S, 3, 24, exploit};
rule(request)       -> {60 * ?S, 600, 1, flood};
rule(probe)         -> {60 * ?S, 20, 24, port_scan}.

%% a suspect from this many events in the window (below the rule)
suspect_at(auth_same) -> 5;
suspect_at(request) -> 300;
suspect_at(_) -> 1.

init(#{id := Id, kind := Kind, site := Site, addr := Addr} = Spec) ->
    {ok, #{id => Id, kind => Kind, site => Site, addr => Addr, exposure => maps:get(exposure, Spec),
           weak => maps:get(weak, Spec, false), vulnerable => maps:get(vulnerable, Spec, false),
           sessions => maps:get(sessions, Spec, []),
           %% a full eagent owner on top of the light one (phase 2): readings go to eagent
           full => maps:get(full_owner, Spec, false),
           camps => psim_scenario:targeting(Spec),
           now => maps:get(sim_ns, Spec, 0),
           %% antodon: Antodon's real detection (psim_antodon); model: this module's rules
           detection => persistent_term:get({psim, detection}, antodon),
           antodon => psim_antodon:new(),
           w => #{},                 %% {Event, Src} => [{T, N}], newest first
           blocks => #{},            %% Src => Until
           blocks_out => #{},        %% Dst => Until
           block_times => [],        %% when this component blocked (the rate guard's hour)
           pending => [],            %% [{Type, Src, Hours, Finding}] proposed this step
           refused => #{},           %% Src => Until: not proposed again before
           suspects => #{},          %% Src => last seen
           src_cid => #{},           %% Src => the campaign it came with
           delivered => #{},         %% Cid => events that reached it
           outcome => #{},           %% Cid => #{first, detected, blocked, compromised}
           compromised => undefined, %% {Cid, T}
           refusals => #{},          %% reason => count
           false_blocks => [],       %% legitimate sources it blocked
           findings => #{},          %% finding => count
           outage_s => 0, dropped => 0, c2_contacts => 0}}.

telemetry(_Sample, D) -> D.
fault(_Fault, D) -> D.

limits(#{compromised := C, pending := P, suspects := Su}) ->
    [compromised || C =/= undefined] ++ [under_attack || P =/= [] orelse map_size(Su) > 0].

severity(compromised) -> critical;
severity(_) -> warning.

valid(_) -> true.

actions() -> [block_ip, block_out, perimeter_block].

validator_state(#{sessions := Ss}) -> #{sessions => Ss}.

%% what a block is decided on: who is signed in, and this hour's blocks
validator_state(Type, _Payload, #{sessions := Ss, block_times := Bt, now := Now}) ->
    Recent = length([T || {T, normal} <- Bt, T > Now - ?HOUR]),
    Volume = length([T || {T, volume} <- Bt, T > Now - ?HOUR]),
    #{sessions => Ss, recent => Recent, recent_volume => Volume, type => Type}.

%% each component's blocks are its own business
validator_route() -> entity.

start_action(#{decision := approved}, Type, #{src := Src, hours := H} = Payload, #{sim_ns := Now}, D) ->
    Until = Now + H * ?HOUR,
    Class = case H =< 1 of true -> volume; false -> normal end,
    D1 = D#{block_times := [{Now, Class} | [X || {T, _} = X <- maps:get(block_times, D), T > Now - ?HOUR]]},
    Legit = psim_scenario:legit_source(Src),
    D2 = case Legit of
        true -> D1#{false_blocks := lists:usort([Src | maps:get(false_blocks, D1)]),
                    false_by => (maps:get(false_by, D1, #{}))#{maps:get(finding, Payload, unknown) =>
                                                              maps:get(maps:get(finding, Payload, unknown), maps:get(false_by, D1, #{}), 0) + 1}};
        false -> D1
    end,
    case Type of
        block_ip ->
            mark(blocked, cid_of(Src, D2), Now, D2#{blocks := (maps:get(blocks, D2))#{Src => Until}});
        block_out ->
            mark(blocked, <<"c2">>, Now, D2#{blocks_out := (maps:get(blocks_out, D2))#{Src => Until}});
        perimeter_block ->
            %% the site's firewall drops it for everyone behind it, from the next step
            true = ets:insert(psim_perimeter, {{maps:get(site, D2), Src}, Now, Until}),
            D2
    end.

hold(D) -> D#{pending := []}.

advance(#{sim_ns := From}, To, D0) ->
    D1 = expire(To, D0#{pending := [], now := To}),
    {Events, D1a} = perimeter_drop(traffic(From, To, D1), From, D1),
    D2 = lists:foldl(fun(E, D) -> deliver(E, From, To, D) end, D1a, lists:reverse(Events)),
    D3 = outage(Events, To - From, D2),
    D4 = c2(From, To, D3),
    D5 = case maps:get(detection, D4) of
        antodon -> detect_antodon(Events, From, To, D4);
        model -> detect(Events, To, D4)
    end,
    {ok, prune_suspects(To, D5)}.

%% -- traffic ----------------------------------------------------------------------

traffic(From, To, #{id := Id, camps := Camps} = D) ->
    lists:append([traffic(psim_scenario:campaign(Cid), From, To, Id, D) || Cid <- Camps]).

traffic(C, From, To, Id, #{blocks := Bl} = D) ->
    case psim_scenario:active(C, From, To) of
        false -> [];
        true ->
            Ev = maps:get(event, C),
            Cid = maps:get(id, C),
            [{Cid, Ev, Src, N} || Src <- psim_scenario:sources(C, D, From),
                                  not blocked(Src, Bl),
                                  N <- [psim_scenario:count(C, Src, Id, From, To)], N > 0]
    end.

%% blocked here: the address, or a range holding it
blocked(Src, Bl) ->
    maps:is_key(Src, Bl) orelse
        lists:any(fun(K) -> binary:match(K, <<"/">>) =/= nomatch andalso psim_rules:in_net(Src, K) end, maps:keys(Bl)).

%% traffic the site's firewall drops: blocked (by the perimeter) for the
%% campaign it belongs to, and counted, but it never reaches the component
perimeter_drop(Events, From, D) ->
    lists:foldl(fun({Cid, _Ev, Src, N} = E, {Keep, Acc}) ->
                        case perimeter(Src, From, Acc) of
                            true ->
                                Acc1 = mark(perimeter, Cid, From, mark(blocked, Cid, From, mark(first, Cid, From, Acc))),
                                {Keep, Acc1#{dropped := maps:get(dropped, Acc1) + N}};
                            false -> {[E | Keep], Acc}
                        end
                end, {[], D}, Events).

%% dropped at the site's firewall: internet sources only (lateral traffic stays inside)
perimeter(<<"10.", _/binary>>, _, _) -> false;
perimeter(Src, From, #{site := Site}) ->
    case ets:lookup(psim_perimeter, {Site, Src}) of
        [{_, Since, Until}] -> Since =< From andalso Until > From;
        [] -> false
    end.

%% first: the window's start (the traffic arrived during it)
deliver({Cid, Ev, Src, N}, From, To, #{w := W, delivered := Dl, src_cid := Sc} = D) ->
    Key = {Ev, Src},
    D1 = D#{w := W#{Key => [{To, N} | maps:get(Key, W, [])]},
            delivered := Dl#{Cid => maps:get(Cid, Dl, 0) + N},
            src_cid := case maps:is_key(Src, Sc) of true -> Sc; false -> Sc#{Src => Cid} end},
    crack(Cid, To, mark(first, Cid, From, D1)).

%% compromised once crack_after events of one campaign have reached it
crack(_Cid, _To, #{compromised := {_, _}} = D) -> D;
crack(Cid, To, #{delivered := Dl, weak := Weak, vulnerable := Vuln, site := Site, addr := Addr} = D) ->
    C = psim_scenario:campaign(Cid),
    Eligible = case maps:get(event, C) of
        exploit -> Vuln;
        E when E =:= auth_same; E =:= auth_distinct -> Weak;
        _ -> false
    end,
    case {Eligible, maps:get(crack_after, C, undefined)} of
        {true, N} when is_integer(N) ->
            case maps:get(Cid, Dl, 0) >= N of
                true ->
                    true = ets:insert(psim_compromised, {Site, Addr, To}),
                    mark(compromised, Cid, To, D#{compromised := {Cid, To}});
                false -> D
            end;
        _ -> D
    end.

%% a web server out of service while its requests exceed its capacity
outage(Events, StepNs, #{kind := web, outage_s := O} = D) ->
    Reqs = lists:sum([N || {_, request, _, N} <- Events]),
    case Reqs > ?WEB_CAPACITY * StepNs / ?S of
        true -> D#{outage_s := O + StepNs div ?S};
        false -> D
    end;
outage(_, _, D) -> D.

%% a compromised component calls its C2; a known indicator is detected at once
c2(From, To, #{compromised := {_, Since}, blocks_out := Bo, id := Id} = D) when Since < To ->
    case psim_scenario:c2() of
        #{dst := Dst, ioc_known := Known} = C ->
            case maps:is_key(Dst, Bo) of
                true -> D;
                false ->
                    N = psim_scenario:count(C#{from := Since, to := To + 1}, Id, Id, From, To),
                    D1 = (mark(first, <<"c2">>, From, D))#{c2_contacts := maps:get(c2_contacts, D) + N},
                    case Known andalso N > 0 of
                        true -> propose(block_out, Dst, 24, ioc, <<"c2">>, To, D1);
                        false -> D1
                    end
            end;
        undefined -> D
    end;
c2(_, _, D) -> D.

%% -- detection --------------------------------------------------------------------

%% Antodon's real detection over the lines this component wrote (psim_antodon):
%% its proposals through propose/7, every source it saw a suspect.
detect_antodon(Events, From, To, #{kind := Kind, addr := Addr, antodon := A0} = D) ->
    {Props, Seen, A1} = psim_antodon:step(Events, From, To, #{kind => Kind, addr => Addr}, A0),
    D1 = D#{antodon := A1, suspects := maps:merge(maps:get(suspects, D), maps:from_list([{S, To} || S <- Seen]))},
    lists:foldl(fun({block_ip, Src, H, Finding}, Acc) ->
                    propose(block_ip, Src, H, Finding, cid_of(Src, Acc), To, Acc)
                end, D1, Props).

%% the campaign of an address, or of the first source a range holds
cid_of(Src, #{src_cid := Sc} = D) ->
    case binary:match(Src, <<"/">>) of
        nomatch -> src_cid(Src, D);
        _ -> case [C || {S, C} <- maps:to_list(Sc), psim_rules:in_net(S, Src)] of [C | _] -> C; [] -> undefined end
    end.

detect(Events, To, D) ->
    Keys = lists:usort([{Ev, Src} || {_, Ev, Src, _} <- Events]),
    lists:foldl(fun(K, Acc) -> detect1(K, To, Acc) end, D, Keys).

detect1({Ev, Src} = Key, To, #{w := W} = D) ->
    {Win, Threshold, Hours, Finding} = rule(Ev),
    Recent = [{T, N} || {T, N} <- maps:get(Key, W, []), T > To - Win],
    Sum = lists:sum([N || {_, N} <- Recent]),
    D1 = D#{w := W#{Key => Recent}},
    D2 = case Sum >= suspect_at(Ev) of
        true -> D1#{suspects := (maps:get(suspects, D1))#{Src => To}};
        false -> D1
    end,
    case Sum >= Threshold of
        true -> propose(block_ip, Src, Hours, Finding, src_cid(Src, D2), To, D2);
        false -> D2
    end.

propose(Type, Src, Hours, Finding, Cid, To, #{refused := Rf, blocks := Bl, blocks_out := Bo, pending := P} = D) ->
    Blocked = case Type of block_out -> maps:is_key(Src, Bo); _ -> maps:is_key(Src, Bl) end,
    Held = maps:get(Src, Rf, 0) > To,
    case Blocked orelse Held orelse lists:keymember(Src, 2, P) of
        true -> D;
        false ->
            Fs = maps:get(findings, D),
            mark(detected, Cid, To, D#{pending := [{Type, Src, Hours, Finding} | P],
                                       findings := Fs#{Finding => maps:get(Finding, Fs, 0) + 1}})
    end.

step_actions(#{id := Id, version := V, lifecycle := L}, #{pending := P}) when L =/= safe_hold ->
    [#{procedure => ?PROC, version => 1,
       key => iolist_to_binary([Id, "/", atom_to_binary(T), "/", Src, "/", integer_to_binary(V)]),
       type => T, payload => #{src => Src, hours => H, finding => F}}
     || {T, Src, H, F} <- lists:reverse(P)];
step_actions(_, _) -> [].

%% refused by a guard: not proposed again for 10 minutes, and counted
action_rejected(#{sim_ns := Now}, #{payload := #{src := Src}}, Reasons, #{refused := Rf, refusals := Rs} = D) ->
    D#{refused := Rf#{Src => Now + ?REFUSED_NS},
       refusals := lists:foldl(fun(R, Acc) -> Acc#{R => maps:get(R, Acc, 0) + 1} end, Rs, Reasons)}.

%% -- bookkeeping ------------------------------------------------------------------

expire(Now, #{blocks := Bl, blocks_out := Bo, refused := Rf} = D) ->
    Live = fun(M) -> maps:filter(fun(_, U) -> U > Now end, M) end,
    D#{blocks := Live(Bl), blocks_out := Live(Bo), refused := Live(Rf)}.

prune_suspects(Now, #{suspects := Su, w := W} = D) ->
    D#{suspects := maps:filter(fun(_, T) -> T > Now - ?SUSPECT_NS end, Su),
       %% windows with nothing in the last 10 minutes go
       w := maps:filter(fun(_, [{T, _} | _]) -> T > Now - ?SUSPECT_NS; (_, []) -> false end, W)}.

src_cid(Src, #{src_cid := Sc}) -> maps:get(Src, Sc, undefined).

%% the first time of each milestone, per campaign
mark(_What, undefined, _T, D) -> D;
mark(What, Cid, T, #{outcome := O} = D) ->
    Oc = maps:get(Cid, O, #{}),
    case maps:is_key(What, Oc) of
        true -> D;
        false -> D#{outcome := O#{Cid => Oc#{What => T}}}
    end.

%% -- reports and views ------------------------------------------------------------

report(_Ctx, #{suspects := Su, compromised := C, blocks := Bl} = D) ->
    Top = lists:sublist(lists:reverse(lists:keysort(2, maps:to_list(Su))), ?MAX_SUSPECTS),
    #{suspects => maps:from_list([{S, 1} || {S, _} <- Top]),
      compromised => case C of undefined -> 0; _ -> 1 end,
      blocks => map_size(Bl),
      fleet => fleet_report(D)}.

%% For the fleet controller (fleet:merge/3), as a host reports it, once per
%% 30 simulated seconds (the live controller's round): its attackers of the
%% last hour and its blocks.
fleet_report(#{detection := antodon, now := Now, id := Id, antodon := #{camp := Camp}, blocks := Bl})
  when Now rem (30 * ?S) < 5 * ?S ->
    #{Id => #{attackers => detect_campaign:attackers(Camp, Now div 1_000_000),
              blocked => [B || B <- maps:keys(Bl), binary:match(B, <<"/">>) =:= nomatch]}};
fleet_report(_) -> #{}.

summary(D) ->
    V = maps:with([kind, site, addr, exposure, weak, vulnerable, outcome, compromised, refusals, false_blocks, false_by,
                   findings, outage_s, c2_contacts, delivered], D),
    V#{blocks_now => map_size(maps:get(blocks, D))}.

physics_state(_) -> #{}.

limit_defaults() -> #{}.

aggregate0() -> #{suspects => #{}, compromised => 0, blocks => 0, fleet => #{}}.

aggregate_merge(A, B) ->
    Su = maps:fold(fun(K, V, Acc) -> Acc#{K => maps:get(K, Acc, 0) + V} end,
                   maps:get(suspects, A, #{}), maps:get(suspects, B, #{})),
    #{suspects => cap(Su), compromised => maps:get(compromised, A, 0) + maps:get(compromised, B, 0),
      blocks => maps:get(blocks, A, 0) + maps:get(blocks, B, 0),
      fleet => maps:merge(maps:get(fleet, A, #{}), maps:get(fleet, B, #{}))}.

%% the 1,000 sources seen at the most components
cap(Su) when map_size(Su) =< 1000 -> Su;
cap(Su) -> maps:from_list(lists:sublist(lists:reverse(lists:keysort(2, maps:to_list(Su))), 1000)).

cluster_goal(Goal, _Latest) -> Goal.

procedures() ->
    [#{id => ?PROC, version => 1, purpose => <<"Antodon R0: block what the detection rules find">>,
       params => #{}, evidence => #{min_shadow_decisions => 1, min_executions => 1, max_failure_rate => 1.0,
                                    max_safety_violations => 0},
       status => active, approvals => [#{by => <<"installation">>, scripted => true, for => active}],
       previous => none}].

plural() -> "components".

%% -- ese_agent: the component's full eagent owner (phase 2) ---------------------------
%%
%% Its metrics are what Antodon's monitor watches on a component, each with
%% its normal range; eagent's monitor opens an alert when one leaves it.

metrics() ->
    [{<<"auth_failures_per_min">>, <<"failed logins in the last minute, all sources">>, <<"1/min">>, 20},
     {<<"exploits_per_min">>, <<"exploit attempts in the last minute">>, <<"1/min">>, 0},
     {<<"probes_per_min">>, <<"port probes in the last minute">>, <<"1/min">>, 10},
     {<<"requests_per_s">>, <<"requests per second, last minute">>, <<"1/s">>, 800},
     {<<"suspect_sources">>, <<"sources with signs of attack, last 10 minutes">>, <<"count">>, 5},
     {<<"blocks_last_hour">>, <<"addresses this component blocked in the last hour">>, <<"count">>, 25},
     {<<"compromised">>, <<"1 when the component is compromised">>, <<"flag">>, 0},
     {<<"c2_contacts">>, <<"calls to a command-and-control address so far">>, <<"count">>, 0}].

profile(#{id := Id, kind := Kind}) ->
    K = atom_to_binary(Kind),
    #{owner_of => [<<"the ">>, K, <<" component ">>, Id, <<" of a protected system">>],
      name => <<"Component ", Id/binary>>,
      description => <<"A ", K/binary, " component protected by Antodon: its security signals.">>,
      metrics => [#{<<"name">> => N, <<"description">> => Desc, <<"unit">> => U, <<"min">> => 0, <<"max">> => Max}
                  || {N, Desc, U, Max} <- metrics()],
      manual => <<"\n\nPOST /commands {\"type\": \"block_ip\", \"src\": \"a.b.c.d\", \"hours\": n}.">>}.

readings(_Ctx, #{full := false}) -> #{};
readings(_Ctx, #{full := true, w := W, now := Now} = D) ->
    Min = fun(Evs) -> lists:sum([N || {{Ev, _}, L} <- maps:to_list(W), lists:member(Ev, Evs),
                                      {T, N} <- L, T > Now - 60 * ?S]) end,
    #{<<"auth_failures_per_min">> => Min([auth_same, auth_distinct]),
      <<"exploits_per_min">> => Min([exploit]),
      <<"probes_per_min">> => Min([probe]),
      <<"requests_per_s">> => Min([request]) / 60,
      <<"suspect_sources">> => map_size(maps:get(suspects, D)),
      <<"blocks_last_hour">> => length([T || {T, _} <- maps:get(block_times, D), T > Now - ?HOUR]),
      <<"compromised">> => case maps:get(compromised, D) of undefined -> 0; _ -> 1 end,
      <<"c2_contacts">> => maps:get(c2_contacts, D)}.

api_command(_Id, #{<<"type">> := <<"block_ip">>, <<"src">> := Src} = J, _Status) when is_binary(Src) ->
    {command, block_ip, #{src => Src, hours => maps:get(<<"hours">>, J, 24)}};
api_command(_Id, #{<<"type">> := <<"ping">>}, _Status) -> {reply, 200, #{pong => true}};
api_command(_, _, _) -> {error, <<"type must be safe_hold, resume, block_ip with src (and hours), or ping">>}.

incident_prompt(Mgr, #{n := N, degraded := Dg} = Agg) ->
    iolist_to_binary(io_lib:format("~s: ~p of ~p components under attack, ~p compromised",
                                   [Mgr, Dg, N, maps:get(compromised, Agg, 0)])).

incident_rules(#{n := N, degraded := Dg} = Agg) ->
    iolist_to_binary(io_lib:format("~p of ~p components under attack, ~p compromised; ~p suspect sources",
                                   [Dg, N, maps:get(compromised, Agg, 0), map_size(maps:get(suspects, Agg, #{}))])).
