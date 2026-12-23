%% ese_mgr.erl
%% A logical manager of the hierarchy (specification §9): the constellation
%% orchestrator, a shell, a plane or a cluster manager. One process each.
%%
%% Down (HIE-001, HIE-004): set_goal/3 gives it a goal; it passes the goal
%% to each child, a satellite as a set_goal command carrying this manager's
%% epoch, a manager as a goal, at most `fanout_limit` in flight at once
%% (HIE-005). Each child answers once: a satellite with its command's
%% outcome, a manager when its whole subtree has answered, with the counts.
%% When all children have answered, it reports the counts to whoever gave it
%% the goal.
%%
%% Up (HIE-002, HIE-003): satellites send their cluster manager a compact
%% summary after each clock step; every manager, once all its children have
%% reported for a simulation time, sends its parent one aggregate for that
%% time (counts by lifecycle, alerts, propellant minimum and sum). It keeps
%% the latest aggregate only, never its children's histories, and talks only
%% to its children and its parent (HIE-007).
%%
%% Incidents (MOD-003): when a cluster's aggregate first shows degraded or
%% held satellites, its manager opens one incident and asks for one analysis
%% through the model gate (ese_model), with a rule-based analysis as the
%% no-model path. However many satellites are affected, the cluster asks
%% once; the incident closes when the cluster is healthy again.
-module(ese_mgr).
-compile({no_auto_import, [register/2]}).
-behaviour(gen_server).

-export([start_link/1, set_goal/3, run_goal/3, summary/4, escalate/2, info/1, whereis/1, register/2]).
-export([transfer/3]).
-export([epoch/1]).
-ifdef(TEST).
-export([goal_timeout/1]).
-endif.
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(TAB, ese_managers).

%% Spec: #{id, level (constellation | shell | plane | cluster), parent (id |
%% undefined), children ([id]), child_kind (entity | mgr), epoch, fanout_limit}.
start_link(Spec) -> gen_server:start_link(?MODULE, Spec, []).

%% A goal: #{goal_id, payload, deadline_sim_ns}. ReplyTo gets
%% {goal_done, GoalId, #{accepted, rejected, duplicate}} once.
set_goal(Mgr, Goal, ReplyTo) -> gen_server:cast(pid(Mgr), {set_goal, Goal, ReplyTo}).

%% Give the goal and wait for its counts.
run_goal(Mgr, #{goal_id := G} = Goal, Timeout) ->
    set_goal(Mgr, Goal, self()),
    receive {goal_done, G, Counts} -> {ok, Counts}
    after Timeout -> {error, timeout}
    end.

%% A child's report for simulation time T: Agg is an aggregate (see agg/1).
summary(Mgr, Child, T, Agg) ->
    case pid(Mgr) of
        undefined -> ok;
        P -> gen_server:cast(P, {summary, Child, T, Agg})
    end.

%% Something a satellite's manager must know about: a command the Safety
%% Validator could not decide in time (SAFE-008). Counted, the last few kept.
escalate(Mgr, Escalation) ->
    case pid(Mgr) of
        undefined -> ok;
        P -> gen_server:cast(P, {escalation, Escalation})
    end.

info(Mgr) -> gen_server:call(pid(Mgr), info).

%% Move a satellite from one cluster to another (§9.5): the new manager takes
%% it as a child and tells it so (its id and epoch), then the old one lets go.
%% From then on the satellite refuses commands from the old manager.
transfer(SatId, From, To) ->
    ok = gen_server:call(pid(To), {add_child, SatId}),
    ok = gen_server:call(pid(From), {remove_child, SatId}).

%% Goals in progress, kept outside the manager so a restarted one resumes them.
-define(GOALS, ese_mgr_goals).          %% {{MgrId, GoalId}, Goal, Waiters}

whereis(Id) ->
    case ets:lookup(?TAB, Id) of
        [{_, P}] -> P;
        [] -> undefined
    end.

register(Id, Pid) -> ets:insert(?TAB, {Id, Pid}), ok.

pid(P) when is_pid(P) -> P;
pid(Id) -> ?MODULE:whereis(Id).

%% epoch(Id) -> integer(): the manager's current epoch (0 before it first starts); a command
%% stamped with an earlier one is from an earlier life of the manager and is refused.
epoch(Id) ->
    case ets:lookup(ese_mgr_epochs, Id) of
        [{_, E}] -> E;
        [] -> 0
    end.

%% -- gen_server ---------------------------------------------------------------

init(#{id := Id, level := Level, children := Children} = Spec) ->
    ?MODULE:register(Id, self()),
    %% a manager that starts again takes the next epoch, and tells its
    %% satellites: commands from its earlier life are then refused (§9.5, HIE-009)
    Epoch = case ets:lookup(ese_mgr_epochs, Id) of
        [{_, Prev}] -> max(maps:get(epoch, Spec, 1), Prev + 1);
        [] -> maps:get(epoch, Spec, 1)
    end,
    ets:insert(ese_mgr_epochs, {Id, Epoch}),
    Kind = maps:get(child_kind, Spec, mgr),
    _ = case {Kind, Epoch > maps:get(epoch, Spec, 1)} of
        {entity, true} -> [gen_server:cast(P, {membership, Id, Epoch}) || C <- Children, P <- [ese:whereis(C)], is_pid(P)];
        _ -> ok
    end,
    %% a restarted manager resumes its goals in progress: sent again to every
    %% child; those that already applied one answer duplicate (HIE-006)
    [gen_server:cast(self(), {set_goal, G, To}) || [G, W] <- ets:match(?GOALS, {{Id, '_'}, '$1', '$2'}), To <- W],
    {ok, #{id => Id, level => Level, parent => maps:get(parent, Spec, undefined),
           children => Children, expected => length(Children),
           child_kind => Kind, epoch => Epoch,
           fanout => maps:get(fanout_limit, Spec, 1000),
           goals => #{}, queue => queue:new(), inflight => 0,
           sums => #{}, latest => undefined, escalations => 0, last_escalations => [],
           incident => undefined, last_incident => undefined, incidents => 0}}.

handle_call({add_child, C}, _From, #{children := Cs, expected := E, id := Id, epoch := Ep} = S) ->
    case lists:member(C, Cs) of
        true -> {reply, ok, S};
        false ->
            _ = case ese:whereis(C) of
                P when is_pid(P) -> gen_server:cast(P, {membership, Id, Ep});
                _ -> ok
            end,
            {reply, ok, S#{children := [C | Cs], expected := E + 1}}
    end;
handle_call({remove_child, C}, _From, #{children := Cs, expected := E} = S) ->
    case lists:member(C, Cs) of
        true -> {reply, ok, S#{children := lists:delete(C, Cs), expected := E - 1}};
        false -> {reply, ok, S}
    end;
handle_call(info, _From, S) ->
    {reply, (maps:with([id, level, parent, expected, epoch, latest, inflight, escalations, last_escalations,
                        incident, last_incident, incidents], S))#{
              goals => maps:size(maps:get(goals, S)), queued => queue:len(maps:get(queue, S))}, S}.

handle_cast({set_goal, #{goal_id := G} = Goal, ReplyTo}, #{children := Cs, goals := Gs, queue := Q} = S) ->
    case maps:find(G, Gs) of
        {ok, #{waiters := W} = E} ->
            %% the same goal again while it runs: once only, and this caller is answered too
            W1 = lists:usort([ReplyTo | W]),
            ets:insert(?GOALS, {{maps:get(id, S), G}, Goal, W1}),
            {noreply, S#{goals := Gs#{G := E#{waiters := W1}}}};
        error ->
            ets:insert(?GOALS, {{maps:get(id, S), G}, Goal, [ReplyTo]}),
            Q1 = lists:foldl(fun(C, Acc) -> queue:in({C, Goal}, Acc) end, Q, Cs),
            Timer = erlang:send_after(goal_timeout(maps:get(level, S)), self(), {goal_timeout, G}),
            Entry = #{pending => length(Cs), accepted => 0, rejected => 0, duplicate => 0, timeout => 0,
                      waiters => [ReplyTo], timer => Timer},
            {noreply, finish_if_done(G, pump(S#{goals := Gs#{G => Entry}, queue := Q1}))}
    end;
%% Each child counts once per simulation time: a repeated or late summary is
%% ignored. A time completes when every child reported; when a child already
%% reports a newer time, the older one is reported as it is, with the number of
%% children missing from it, so one silent child never holds the hierarchy back.
handle_cast({summary, Child, T, Agg}, #{sums := Sums} = S) ->
    case T =< reported(S) of
        true -> {noreply, S};                                         %% late: already reported
        false ->
            {Seen, Acc} = maps:get(T, Sums, {#{}, agg0()}),
            case maps:is_key(Child, Seen) of
                true -> {noreply, S};                                 %% this child already counted for T
                false ->
                    Sums1 = Sums#{T => {Seen#{Child => true}, merge(Acc, Agg)}},
                    %% older times waiting only when a child is a step ahead: usually none
                    S1 = case map_size(Sums1) of
                        1 -> S#{sums := Sums1};
                        _ -> flush_older(T, S#{sums := Sums1})
                    end,
                    {noreply, maybe_complete(T, S1)}
            end
    end;
handle_cast({escalation, E}, #{escalations := N, last_escalations := L} = S) ->
    {noreply, S#{escalations := N + 1, last_escalations := lists:sublist([E | L], 8)}};
handle_cast(_Msg, S) ->
    {noreply, S}.

%% a satellite's answer to the command sent for goal G
handle_info({command_ack, CmdId, Status}, S) ->
    [G | _] = binary:split(CmdId, <<"/">>),
    {noreply, answered(G, #{Status => 1}, S)};
%% the analysis of an incident, from the model or its no-model path
handle_info({model_result, {incident, Id}, Res}, #{incident := #{id := Id} = I} = S) ->
    {noreply, S#{incident := I#{analysis => maps:get(answer, Res), path => maps:get(path, Res),
                                reason => maps:get(reason, Res), analysed_ms => wall_ms()}}};
handle_info({model_result, {incident, Id}, Res}, #{last_incident := #{id := Id} = I} = S) ->
    {noreply, S#{last_incident := I#{analysis => maps:get(answer, Res), path => maps:get(path, Res),
                                     reason => maps:get(reason, Res)}}};
%% a child manager's subtree has answered goal G
handle_info({goal_done, G, Counts}, S) ->
    {noreply, answered(G, Counts, S)};
%% the goal's time is up: the children that have not answered count as timeout
handle_info({goal_timeout, G}, #{goals := Gs, queue := Q, inflight := In} = S) ->
    case maps:find(G, Gs) of
        {ok, #{pending := P} = E} ->
            Queued = [X || {_, #{goal_id := G1}} = X <- queue:to_list(Q), G1 =:= G],
            Q1 = queue:filter(fun({_, #{goal_id := G1}}) -> G1 =/= G end, Q),
            Sent = P - length(Queued),
            S1 = S#{goals := Gs#{G := E#{pending := 0, timeout := P}}, queue := Q1, inflight := max(0, In - Sent)},
            {noreply, finish_if_done(G, pump(S1))};
        error -> {noreply, S}
    end;
handle_info(_Info, S) ->
    {noreply, S}.

%% -- goals ----------------------------------------------------------------------

answered(G, Counts, #{goals := Gs, inflight := In} = S) ->
    case maps:find(G, Gs) of
        {ok, #{pending := P} = E} ->
            E1 = maps:fold(fun(K, V, Acc) when K =:= accepted; K =:= rejected; K =:= duplicate; K =:= timeout ->
                                   Acc#{K := maps:get(K, Acc) + V};
                              (_, _, Acc) -> Acc
                           end, E#{pending := P - 1}, Counts),
            finish_if_done(G, pump(S#{goals := Gs#{G := E1}, inflight := max(0, In - 1)}));
        error ->
            S
    end.

finish_if_done(G, #{goals := Gs} = S) ->
    case maps:get(G, Gs) of
        #{pending := 0, waiters := W, timer := Timer} = E ->
            _ = erlang:cancel_timer(Timer),
            Counts = maps:with([accepted, rejected, duplicate, timeout], E),
            [To ! {goal_done, G, Counts} || To <- W],
            ets:delete(?GOALS, {maps:get(id, S), G}),
            S#{goals := maps:remove(G, Gs)};
        _ -> S
    end.

%% Send queued work while fewer than fanout_limit are in flight.
pump(#{inflight := In, fanout := F, queue := Q} = S) when In < F ->
    case queue:out(Q) of
        {empty, _} -> S;
        {{value, {Child, Goal}}, Q1} ->
            case send(Child, Goal, S) of
                ok -> pump(S#{queue := Q1, inflight := In + 1});
                gone -> pump(answered_gone(Child, Goal, S#{queue := Q1}))
            end
    end;
pump(S) -> S.

send(Child, #{goal_id := G} = Goal0, #{child_kind := entity, epoch := E, id := Me} = S) ->
    Goal = cluster_goal(Goal0, S),
    case ese:whereis(Child) of
        undefined -> gone;
        Pid ->
            Cmd = <<G/binary, "/", Child/binary>>,
            ese_metrics:incr(goal),
            gen_server:cast(Pid, {command, #{command_id => Cmd, idempotency_key => Cmd, type => set_goal,
                                             expected_state_version => undefined, source_id => Me, source_epoch => E,
                                             deadline_sim_ns => maps:get(deadline_sim_ns, Goal),
                                             payload => (maps:get(payload, Goal))#{goal_id => G}}, self()}),
            ok
    end;
send(Child, Goal, #{child_kind := mgr}) ->
    case ?MODULE:whereis(Child) of
        undefined -> gone;
        Pid -> set_goal(Pid, Goal, self()), ok
    end.

%% A goal as a cluster passes it to its entities: the domain's translation, given
%% the cluster's latest aggregate (a satellite's formation becomes station-keeping).
cluster_goal(Goal, S) ->
    Latest = case S of #{latest := {_, Agg, _}} -> Agg; _ -> undefined end,
    (ese_entity:module()):cluster_goal(Goal, Latest).

%% A child that does not exist answers as rejected, so the goal still completes.
answered_gone(_Child, #{goal_id := G}, #{goals := Gs, inflight := In} = S) ->
    answered(G, #{rejected => 1}, S#{goals := Gs, inflight := In + 1}).

%% A goal's time at each level: lower levels give up first, so a cluster reports
%% its silent satellites as timeout before its parents give up on it, and the
%% counts that reach the top are counts of satellites.
%% A goal's time at a level: the top's, times the level's factor (goal_timeout_factors: a
%% lower level gives up before the one above it, so the one above still answers). The
%% domain names its levels; a cluster's default is 0.7, any other level's 1.0.
goal_timeout(Level) ->
    T = application:get_env(ese, goal_timeout_ms, 60_000),
    F = maps:get(Level, application:get_env(ese, goal_timeout_factors, #{cluster => 0.7}), 1.0),
    round(T * F).

%% -- aggregates by time -------------------------------------------------------------

reported(#{latest := {T, _, _}}) -> T;
reported(_) -> -1.

maybe_complete(T, #{sums := Sums, expected := E} = S) ->
    case maps:get(T, Sums) of
        {Seen, _} when map_size(Seen) >= E -> report(T, S);
        _ -> S
    end.

%% A child reporting T means the times before T will not get more: report them.
flush_older(T, #{sums := Sums} = S) ->
    lists:foldl(fun(T0, Acc) -> report(T0, Acc) end, S, lists:sort([K || K <- maps:keys(Sums), K < T])).

report(T, #{sums := Sums, expected := E} = S) ->
    {Seen, Acc0} = maps:get(T, Sums),
    Acc = Acc0#{missing := maps:get(missing, Acc0) + (E - map_size(Seen))},
    S0 = S#{sums := maps:remove(T, Sums), latest := {T, Acc, wall_ms()}},
    S1 = incident(T, Acc, S0),
    _ = case maps:get(parent, S1) of
        undefined -> ok;
        P -> summary(P, maps:get(id, S1), T, Acc)
    end,
    S1.

%% -- incidents --------------------------------------------------------------------

incident(T, #{degraded := D, safe_hold := H} = Agg, #{level := cluster, id := Id, incident := undefined} = S)
  when D + H > 0 ->
    IncId = iolist_to_binary([Id, "/", integer_to_binary(T)]),
    Mod = ese_entity:module(),
    Prompt = case domain_has(Mod, incident_prompt, 2) of
        true -> Mod:incident_prompt(Id, Agg#{sim_ns => T});
        false -> iolist_to_binary(io_lib:format(
                     "Cluster ~s at simulation time ~p s: ~p of ~p ~s degraded, ~p in safe hold. Alerts: ~0p. "
                     "What is the likely cause and what should the cluster do?",
                     [Id, T div 1_000_000_000, D, maps:get(n, Agg), Mod:plural(), H, maps:get(alert_kinds, Agg)]))
    end,
    NoModel = case domain_has(Mod, incident_rules, 1) of
        true -> Mod:incident_rules(Agg);
        false -> rule_analysis(Agg)
    end,
    ese_model:ask(cluster, #{key => IncId, prompt => Prompt, sim_ns => T, deadline_ms => 60_000},
                    NoModel, self(), {incident, IncId}),
    S#{incident := #{id => IncId, opened_sim_ns => T, degraded => D, safe_hold => H, analysis => pending,
                     opened_ms => wall_ms()},
       incidents := maps:get(incidents, S) + 1};
incident(T, #{degraded := 0, safe_hold := 0}, #{level := cluster, incident := #{} = I} = S) ->
    S#{incident := undefined, last_incident := I#{closed_sim_ns => T}};
incident(_T, _Agg, S) -> S.

domain_has(Mod, F, A) ->
    _ = code:ensure_loaded(Mod),
    erlang:function_exported(Mod, F, A).

%% The no-model path (MOD-001): what the rules alone say, unless the domain says it (incident_rules/1).
rule_analysis(#{alert_kinds := K, degraded := D, safe_hold := H}) ->
    Worst = case lists:reverse(lists:keysort(2, maps:to_list(K))) of
        [{A, N} | _] -> io_lib:format("most common alert ~s (~p)", [A, N]);
        [] -> "no alert raised"
    end,
    Do = case H > 0 of
        true -> io_lib:format("keep held ~s in safe hold; resume each only after its state is valid",
                              [(ese_entity:module()):plural()]);
        false -> io_lib:format("no actuation for degraded ~s until their alerts clear", [(ese_entity:module()):plural()])
    end,
    iolist_to_binary(io_lib:format("Rule-based analysis (no model): ~p degraded, ~p held; ~s. Action: ~s.",
                                   [D, H, Worst, Do])).

%% -- aggregates -------------------------------------------------------------------

agg0() -> maps:merge((ese_entity:module()):aggregate0(),
                     #{n => 0, missing => 0, active => 0, degraded => 0, safe_hold => 0, other => 0, alerts => 0,
                       alert_kinds => #{}}).

%% The engine's counts, and the domain's own fields (aggregate_merge/2).
merge(A, B) ->
    maps:merge((ese_entity:module()):aggregate_merge(A, B),
               #{n => maps:get(n, A) + maps:get(n, B),
                 missing => maps:get(missing, A, 0) + maps:get(missing, B, 0),
                 active => maps:get(active, A) + maps:get(active, B),
                 degraded => maps:get(degraded, A) + maps:get(degraded, B),
                 safe_hold => maps:get(safe_hold, A) + maps:get(safe_hold, B),
                 other => maps:get(other, A) + maps:get(other, B),
                 alerts => maps:get(alerts, A) + maps:get(alerts, B),
                 alert_kinds => merge_kinds(maps:get(alert_kinds, A, #{}), maps:get(alert_kinds, B, #{}))}).

merge_kinds(A, B) when map_size(B) =:= 0 -> A;
merge_kinds(A, B) when map_size(A) =:= 0 -> B;
merge_kinds(A, B) -> maps:merge_with(fun(_, X, Y) -> X + Y end, A, B).

wall_ms() -> erlang:system_time(millisecond).
