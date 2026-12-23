%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% psim_run.erl — one simulation run: a system (psim_system) under a
%% scenario (psim_scenario), each component owned by an eSE light owner that
%% runs Antodon's detection and response (psim_entity), every block through
%% the Safety Validator (psim_rules).
%%
%% The hierarchy: a cluster manager per site, and the system's manager above
%% them. After every step the coordinator reads the system's aggregate: a
%% source suspected at `perimeter_at` or more components (3) is blocked at
%% every site's firewall (a perimeter_block command to each, through its
%% Safety Validator). That is what one component cannot see: a scan, a spray
%% or a botnet, each source light at any one place.
%%
%% run(Opts) -> the report (a map; JSON-ready). Opts:
%%   profile        smb | enterprise (smb)
%%   scale          sites (1)
%%   seed           the scenario's seed (1)
%%   duration_s     simulated time (7200)
%%   step_s         the clock's step (5)
%%   partitions     eSE's partitions (8)
%%   kill_switch    true: the owner stopped automation (false)
%%   detection      antodon: Antodon's real parsers, rules, correlations and
%%                  coordinated-attack detection (psim_antodon, default);
%%                  model: psim's own simplified rules (psim_entity), to compare
%%   perimeter      false: no system coordinator (true)
%%   never_block    the never-block networks (psim_rules' default)
%%   scenario       a list of campaigns instead of psim_scenario:default/3
%%   full_owners    phase 2: full eagent owners on none | critical | all | N
%%                  components (none; psim_eagent)
%%   speed          simulated seconds per wall second; with full owners 1.0
%%                  (eagent's monitor runs on wall time), else as fast as it goes
%%   data_dir       eagent's data with full owners (a directory of its own)
-module(psim_run).

-export([run/1, report_json/1]).

-define(S, 1_000_000_000).
-define(TOP, <<"system">>).

-spec run(map()) -> map().
run(Opts0) ->
    Opts = maps:merge(#{profile => smb, scale => 1, seed => 1, duration_s => 7200, step_s => 5,
                        partitions => 8, kill_switch => false, perimeter => true,
                        perimeter_at => 3, full_owners => none, detection => antodon}, Opts0),
    #{profile := Profile, scale := Scale, seed := Seed, duration_s := Dur, step_s := Step} = Opts,
    System0 = psim_system:build(Profile, Scale, Seed),
    Full = maps:get(full_owners, Opts),
    System = System0#{entities := psim_eagent:choose(Full, maps:get(entities, System0))},
    Speed = maps:get(speed, Opts, case Full of none -> undefined; _ -> 1.0 end),
    Campaigns = maps:get(scenario, Opts, psim_scenario:default(System, Seed, Dur)),
    ok = psim_scenario:install(Campaigns),
    persistent_term:put({psim, detection}, maps:get(detection, Opts)),
    _ = maps:get(detection, Opts) =:= antodon andalso psim_antodon:engine(),
    Eagent = case Full of
        none -> [];
        _ -> psim_eagent:start(maps:get(data_dir, Opts))
    end,
    Sup = start_ese(Opts),
    Tabs = [ets:new(T, [named_table, public | Type]) || {T, Type} <- [{psim_perimeter, [set]},
                                                                     {psim_compromised, [bag]}]],
    try
        Mem0 = erlang:memory(processes),
        T0 = erlang:monotonic_time(millisecond),
        Entities = maps:get(entities, System),
        [{ok, _} = ese:start_entity(E) || E <- Entities],
        start_managers(System),
        StartMs = erlang:monotonic_time(millisecond) - T0,
        Mem1 = erlang:memory(processes),
        Attached = case Full of
            none -> #{};
            _ -> psim_eagent:attach(Entities, maps:get(sites, System))
        end,
        Mem1e = erlang:memory(total),
        _ = erlang:system_flag(scheduler_wall_time, true),
        Sched0 = scheduler:sample(),
        Wall0 = erlang:system_time(millisecond),
        {ok, C} = ese_clock:start_link(#{run_id => <<"psim">>, step_ns => Step * ?S}),
        unlink(C),
        Steps = Dur div Step,
        {StepMs, Coord} = loop(Steps, Opts#{speed => Speed}, System, [], #{perimeter => #{}, refused => #{}}),
        Sched = scheduler:utilization(Sched0, scheduler:sample()),
        Statuses = [{maps:get(id, E), gen_server:call(ese:whereis(maps:get(id, E)), status, 60_000)}
                    || E <- Entities],
        Mem2 = erlang:memory(processes),
        R = report(Opts#{speed => Speed}, System, Campaigns, Statuses, Coord,
                   #{entities => length(Entities), start_ms => StartMs, step_ms => StepMs, steps => Steps,
                     mem_before => Mem0, mem_started => Mem1, mem_end => Mem2}),
        Util = round1(100 * element(2, lists:keyfind(total, 1, Sched)) * erlang:system_info(schedulers_online)),
        Perf = (maps:get(performance, R))#{cpu_percent_of_one_core => Util,
                                           node_memory_mb => round1(erlang:memory(total) / 1048576)},
        case Full of
            none -> R#{performance := Perf};
            _ -> R#{performance := Perf,
                    eagent => maps:merge(Attached#{node_memory_after_attach_mb => round1(Mem1e / 1048576)},
                                         psim_eagent:report(Statuses, Wall0, Speed, Entities))}
        end
    after
        catch ese_clock:stop(),
        stop_ese(Sup),
        [catch ets:delete(T) || T <- Tabs],
        persistent_term:erase({psim_scenario, campaigns}),
        psim_eagent:stop(Eagent)
    end.

start_ese(#{partitions := P} = Opts) ->
    application:load(ese),
    Policy = maps:merge(psim_rules:default_policy(),
                        maps:with([kill_switch, never_block], Opts)),
    [application:set_env(ese, K, V) || {K, V} <- [{entity, psim_entity}, {safety_rules, psim_rules},
                                                   {partitions, P}, {metrics, false},
                                                   {safety_policy, Policy},
                                                   %% phase 2: full eagent owners, readings into eagent
                                                   {agent, psim_entity},
                                                   {eagent_owners, maps:get(full_owners, Opts) =/= none},
                                                   {eagent_analyze, maps:get(analyze, Opts, true)},
                                                   %% no model: incidents take the domain's rules
                                                   %% (psim_entity:incident_rules/1), as Antodon works without one
                                                   %% (eSE's budget levels are its first domain's; only cluster is ours)
                                                   {model_budget, #{cluster => #{per_sim_minute => 0, concurrent => 0, queue => 0}}}]],
    persistent_term:erase({ese_safety, policy}),
    {ok, Sup} = ese_sup:start_link(),
    unlink(Sup),
    Sup.

stop_ese(Sup) ->
    Ref = monitor(process, Sup),
    exit(Sup, shutdown),
    receive {'DOWN', Ref, _, _, _} -> ok after 60_000 -> ok end,
    [application:unset_env(ese, K) || K <- [entity, safety_rules, partitions, metrics, safety_policy, model_budget,
                                             agent, eagent_owners, eagent_analyze]],
    persistent_term:erase({ese_safety, policy}).

start_managers(#{sites := Sites, entities := Es}) ->
    [{ok, _} = ese_mgr_sup:start_mgr(#{id => Site, level => cluster, parent => ?TOP, epoch => 1,
                                        children => [Id || #{id := Id, site := S} <- Es, S =:= Site],
                                        child_kind => entity})
     || Site <- Sites],
    {ok, _} = ese_mgr_sup:start_mgr(#{id => ?TOP, level => system, children => Sites, child_kind => mgr,
                                      epoch => 1}),
    ok.

%% -- the steps and the coordinator ------------------------------------------------

loop(0, _Opts, _System, Ms, Coord) -> {lists:reverse(Ms), Coord};
loop(N, Opts, System, Ms, Coord) ->
    T0 = erlang:monotonic_time(microsecond),
    {ok, _} = ese_clock:step(1),
    #{sim_ns := Now} = ese_clock:now(),
    Agg = wait_aggregate(Now),
    Coord1 = case maps:get(perimeter, Opts) of
        true -> coordinate(Agg, Now, Opts, System, Coord);
        false -> Coord
    end,
    Took = (erlang:monotonic_time(microsecond) - T0) / 1000,
    pace(maps:get(speed, Opts), maps:get(step_s, Opts), Took),
    loop(N - 1, Opts, System, [Took | Ms], Coord1).

%% paced: a step takes step_s / speed of wall time (a step that took longer
%% is late: its step_ms shows it)
pace(undefined, _, _) -> ok;
pace(Speed, StepS, TookMs) ->
    Left = round(StepS * 1000 / Speed - TookMs),
    case Left > 0 of true -> timer:sleep(Left); false -> ok end.

%% the system's aggregate for this step (managers report as their children do)
wait_aggregate(Now) -> wait_aggregate(Now, erlang:monotonic_time(millisecond) + 60_000).
wait_aggregate(Now, Deadline) ->
    case ese_mgr:info(?TOP) of
        #{latest := {T, Agg, _}} when T >= Now -> Agg;
        _ ->
            case erlang:monotonic_time(millisecond) > Deadline of
                true -> error({no_aggregate, Now});
                false -> receive after 2 -> wait_aggregate(Now, Deadline) end
            end
    end.

%% the system's decisions, blocked at every site's firewall (all its
%% components at once): with Antodon's real detection, the fleet controller's
%% (fleet:decide/2 over the components' reports, as the live one runs it);
%% with the model, sources suspected at perimeter_at components
coordinate(Agg, Now, #{perimeter_at := K} = Opts, #{sites := Sites, entities := Es}, #{perimeter := P} = Coord) ->
    Candidates = case maps:get(detection, Opts, antodon) of
        antodon ->
            case maps:get(fleet, Agg, #{}) of
                Reports when map_size(Reports) > 0 ->
                    FAgg = maps:fold(fun(H, R, A) -> fleet:merge(A, H, R) end, fleet:new(), Reports),
                    [Ip || #{ip := Ip} <- fleet:decide(FAgg, [Id || #{id := Id} <- Es], Now div 1_000_000)];
                _ -> []
            end;
        model -> [Src || {Src, N} <- maps:to_list(maps:get(suspects, Agg, #{})), N >= K]
    end,
    New = lists:sort([Src || Src <- Candidates, not maps:is_key(Src, P), not maps:is_key(Src, maps:get(refused, Coord))]),
    Fws = [Id || #{id := Id, kind := firewall, site := S} <- Es, lists:member(S, Sites)],
    lists:foldl(fun(Src, C) -> perimeter_block(Src, Now, Fws, C) end, Coord, New).

perimeter_block(Src, Now, Fws, #{perimeter := P, refused := Rf} = C) ->
    Results = [command(Fw, perimeter_block, #{src => Src, hours => 24}, Now) || Fw <- Fws],
    case [R || {rejected, #{reason_codes := R}} <- Results] of
        [] -> C#{perimeter := P#{Src => Now}};
        [Reasons | _] -> C#{refused := Rf#{Src => Reasons}}
    end.

command(Id, Type, Payload, Now) ->
    Pid = ese:whereis(Id),
    #{state_version := V, manager_epoch := E} = gen_server:call(Pid, status),
    Key = iolist_to_binary(["coord/", Id, "/", maps:get(src, Payload), "/", integer_to_binary(Now)]),
    gen_server:call(Pid, {command, #{command_id => Key, idempotency_key => Key, type => Type,
                                     expected_state_version => V, source_epoch => E,
                                     deadline_sim_ns => Now + 600 * ?S, payload => Payload}}).

%% -- the report -------------------------------------------------------------------

report(Opts, System, Campaigns, Statuses, Coord, Perf) ->
    Attacks = [C || C <- Campaigns, not maps:get(legit, C, false)],
    PerCampaign = [campaign_report(C, Statuses) || C <- Attacks],
    LegitSrc = lists:usort(lists:append([Ss || #{legit := true, sources := Ss} <- Campaigns])),
    FalseLocal = lists:usort(lists:append([maps:get(false_blocks, S, []) || {_, S} <- Statuses])),
    FalseBy = lists:foldl(fun({_, S}, Acc) -> maps:fold(fun(F, N, A) -> A#{F => maps:get(F, A, 0) + N} end, Acc,
                                                        maps:get(false_by, S, #{})) end, #{}, Statuses),
    FalsePerimeter = [S || S <- maps:keys(maps:get(perimeter, Coord)), lists:member(S, LegitSrc)],
    Refusals = lists:foldl(fun({_, S}, Acc) ->
                               maps:fold(fun(R, N, A) -> A#{R => maps:get(R, A, 0) + N} end, Acc,
                                         maps:get(refusals, S, #{}))
                           end, #{}, Statuses),
    Compromised = [Id || {Id, #{compromised := {_, _}}} <- Statuses],
    #{step_ms := StepMs, steps := Steps, entities := N} = Perf,
    Wall = lists:sum(StepMs) / 1000,
    Sim = Steps * maps:get(step_s, Opts),
    #{run => maps:with([profile, scale, seed, duration_s, step_s, partitions, kill_switch, perimeter,
                        perimeter_at, full_owners, speed], Opts),
      system => #{components => N, sites => length(maps:get(sites, System)),
                  by_kind => count_by(kind, maps:get(entities, System))},
      outcome => #{compromised => length(Compromised), compromised_ids => Compromised,
                   outage_s => lists:sum([maps:get(outage_s, S, 0) || {_, S} <- Statuses]),
                   c2_contacts => lists:sum([maps:get(c2_contacts, S, 0) || {_, S} <- Statuses]),
                   perimeter_blocks => map_size(maps:get(perimeter, Coord)),
                   false_blocks => #{local => FalseLocal, perimeter => FalsePerimeter, by_finding => FalseBy},
                   refusals => Refusals,
                   coordinator_refused => maps:size(maps:get(refused, Coord))},
      campaigns => PerCampaign,
      performance => #{start_ms => maps:get(start_ms, Perf),
                       wall_s => round1(Wall), sim_s => Sim,
                       realtime_factor => round1(Sim / max(Wall, 0.001)),
                       step_ms => #{p50 => pct(StepMs, 50), p95 => pct(StepMs, 95), max => round1(lists:max(StepMs))},
                       memory_mb => round1(maps:get(mem_end, Perf) / 1048576),
                       per_component_kb => round1((maps:get(mem_started, Perf) - maps:get(mem_before, Perf))
                                                  / max(N, 1) / 1024),
                       per_component_end_kb => round1((maps:get(mem_end, Perf) - maps:get(mem_before, Perf))
                                                      / max(N, 1) / 1024)}}.

campaign_report(#{id := Cid} = C, Statuses) ->
    Os = [O || {_, S} <- Statuses, O <- [maps:get(Cid, maps:get(outcome, S, #{}), undefined)], O =/= undefined],
    Hit = [O || #{first := _} = O <- Os],
    Lat = fun(K) -> [(maps:get(K, O) - F) / ?S || #{first := F} = O <- Hit, maps:is_key(K, O)] end,
    TTD = Lat(detected), TTB = Lat(blocked),
    Comp = [O || #{compromised := _} = O <- Hit],
    #{id => Cid, type => maps:get(type, C), sources => case maps:get(sources, C) of
                                                         L when is_list(L) -> length(L); X -> X end,
      reached => length(Hit), detected => length(TTD), blocked => length(TTB), compromised => length(Comp),
      blocked_at_perimeter => length([O || #{perimeter := _} = O <- Hit]),
      stopped => length([O || #{blocked := _} = O <- Hit, not maps:is_key(compromised, O)]),
      time_to_detect_s => #{p50 => pct(TTD, 50), p95 => pct(TTD, 95)},
      time_to_block_s => #{p50 => pct(TTB, 50), p95 => pct(TTB, 95)}}.

count_by(K, Es) ->
    lists:foldl(fun(E, Acc) -> Kd = maps:get(K, E), Acc#{Kd => maps:get(Kd, Acc, 0) + 1} end, #{}, Es).

pct([], _) -> null;
pct(L, P) ->
    S = lists:sort(L),
    round1(lists:nth(max(1, min(length(S), round(P / 100 * length(S)))), S)).

round1(X) -> round(X * 10) / 10.

%% The report as JSON (binary)
report_json(R) -> iolist_to_binary(json:encode(jsonable(R))).

jsonable(M) when is_map(M) -> maps:from_list([{key(K), jsonable(V)} || {K, V} <- maps:to_list(M)]);
jsonable(L) when is_list(L) -> [jsonable(X) || X <- L];
jsonable({_, _} = T) -> jsonable(tuple_to_list(T));
jsonable(X) -> X.

key(K) when is_atom(K) -> K;
key(K) when is_binary(K) -> K;
key(K) -> iolist_to_binary(io_lib:format("~p", [K])).
