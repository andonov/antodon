%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% psim_eagent.erl — phase 2: full eagent owners on top of the light ones.
%%
%% eagent runs in the simulation's node (its core: profiles, metrics, the
%% monitor, approvals; no web server, no model) with its data in a directory
%% of its own. eSE attaches an eagent instance to each chosen component
%% (ese_eagent:attach/1, the profile from psim_entity:profile/1) and to each
%% site (a group its components depend on), and records the component's
%% readings into eagent after every step. eagent's monitor checks each owner
%% every minute of wall time, so a run with full owners is paced to real time
%% (psim_run's speed).
%%
%% What is measured: what the owners cost (attaching, memory, the
%% schedulers' load) and what they see (alerts opened, on which components,
%% how long after the attack first reached the component; whether every
%% compromised component raised its critical alert).
-module(psim_eagent).

-export([start/1, stop/1, choose/2, attach/2, report/4]).

-define(S, 1_000_000_000).

%% eagent's core with its data under Dir.
start(Dir) ->
    Dirs = [{"AGENTS_DATA_DIR", ""}, {"AGENTS_VECTORDB_DIR", "vectordb"}, {"AGENTS_PROFILES_DIR", "profiles"},
            {"AGENTS_METRICS_DIR", "metrics"}, {"AGENTS_PROCEDURES_DIR", "procedures"},
            {"AGENTS_STATS_DIR", "stats"}, {"AGENTLEARN_DATA_DIR", "agentlearn"}, {"AGENTS_DB_DIR", "mnesia"},
            {"ANTODON_AUDIT_DIR", "audit"}],
    [begin P = filename:join(Dir, Sub), ok = filelib:ensure_path(P), os:putenv(V, P) end || {V, Sub} <- Dirs],
    application:load(agents),
    %% eagent refuses new metric series past metrics_max_series (10,000 by
    %% default: some 1,250 owners of 8 metrics); the simulation lifts it
    application:set_env(agents, metrics_max_series, 100_000_000),
    {ok, Started} = application:ensure_all_started([audit, agents]),
    Started.

stop(Started) ->
    [catch application:stop(A) || A <- lists:reverse(Started)],
    ok.

%% Which components get a full owner: none, critical (internet-facing ones,
%% firewalls and databases), all, or the first N critical then the rest.
-spec choose(none | critical | all | pos_integer(), [map()]) -> [map()].
choose(none, Es) -> [E#{full_owner => false} || E <- Es];
choose(all, Es) -> [E#{full_owner => true} || E <- Es];
choose(critical, Es) -> [E#{full_owner => critical(E)} || E <- Es];
choose(N, Es) when is_integer(N) ->
    Order = [Id || #{id := Id} = E <- Es, critical(E)] ++ [Id || #{id := Id} = E <- Es, not critical(E)],
    Full = sets:from_list(lists:sublist(Order, N), [{version, 2}]),
    [E#{full_owner => sets:is_element(Id, Full)} || #{id := Id} = E <- Es].

critical(#{exposure := internet}) -> true;
critical(#{kind := K}) -> K =:= db orelse K =:= firewall.

%% Attach the owners: one per site (a group), one per chosen component. Their
%% monitor judges a window's worst value, as Antodon's security metrics need
%% (a short burst inside a minute is still seen), which eSE's profile does not
%% set: it is set here.
attach(Entities, Sites) ->
    T0 = erlang:monotonic_time(millisecond),
    [ok = ese_eagent:attach_group(S, #{name => <<"Site ", S/binary>>,
                                       description => <<"A site of the protected system">>,
                                       instructions => <<"You are the owner agent of this site's security.">>})
     || S <- Sites],
    Full = [E || #{full_owner := true} = E <- Entities],
    [begin
         ok = ese_eagent:attach(E),
         {ok, P} = device_profiles:get_profile(Id),
         M = maps:get(<<"monitor">>, P, #{}),
         {ok, _} = device_profiles:put_profile(P#{<<"monitor">> => M#{<<"judge">> => <<"window">>}})
     end || #{id := Id} = E <- Full],
    #{owners => length(Full), groups => length(Sites), attach_ms => erlang:monotonic_time(millisecond) - T0}.

%% What the owners saw. Wall0: the system time (ms) of simulation time 0.
report(Statuses, Wall0, Speed, Entities) ->
    Full = [Id || #{id := Id, full_owner := true} <- Entities],
    FullSet = sets:from_list(Full, [{version, 2}]),
    Alerts = [A || A <- eagent_monitor:alerts(#{status => all}), sets:is_element(maps:get(instance, A), FullSet)],
    ToSim = fun(WallMs) -> (WallMs - Wall0) * Speed / 1000 end,
    First = lists:foldl(fun(#{instance := I, opened_at := T}, Acc) ->
                                Acc#{I => min(T, maps:get(I, Acc, T))} end, #{}, Alerts),
    St = maps:from_list(Statuses),
    %% from the first attack traffic at the component to its first alert
    Delays = [ToSim(T) - Reached / ?S
              || {I, T} <- maps:to_list(First),
                 Reached <- [first_reached(maps:get(I, St, #{}))], is_integer(Reached)],
    Compromised = [I || I <- Full, is_tuple(maps:get(compromised, maps:get(I, St, #{}), undefined))],
    Critical = sets:from_list([I || #{instance := I, key := <<"metric:compromised">>} <- Alerts], [{version, 2}]),
    ByKey = lists:foldl(fun(#{key := K}, Acc) -> Acc#{K => maps:get(K, Acc, 0) + 1} end, #{}, Alerts),
    #{owners => length(Full),
      alerts => length(Alerts),
      alerts_by_metric => ByKey,
      components_alerted => map_size(First),
      time_to_alert_s => #{p50 => pct(Delays, 50), p95 => pct(Delays, 95)},
      compromised_with_owner => length(Compromised),
      compromised_alerted => length([I || I <- Compromised, sets:is_element(I, Critical)]),
      analyses => length([A || #{analysis_status := S} = A <- Alerts, S =/= null, S =/= <<"skipped">>])}.

first_reached(#{outcome := O}) ->
    case [F || {_, #{first := F}} <- maps:to_list(O)] of
        [] -> undefined;
        Fs -> lists:min(Fs)
    end;
first_reached(_) -> undefined.

pct([], _) -> null;
pct(L, P) ->
    S = lists:sort(L),
    round(lists:nth(max(1, min(length(S), round(P / 100 * length(S)))), S) * 10) / 10.
