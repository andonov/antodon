%% ese_owner.erl
%% The light owner of one entity in eSE: one process holding the entity's hot
%% operational state and deciding about it (specification §8.4, Appendix A).
%% What the entity is (a satellite, a drone, a robot) is its domain module's,
%% an ese_entity; what follows holds for every kind.
%%
%%   - It owns the state and its state_version (SAT-001): every change it
%%     commits increments the version.
%%   - Telemetry updates it, and each update is checked against the domain's
%%     limits: a violated limit raises an alert, a value back in its range
%%     clears it (SAT-004, SAT-005). At most max_active_alerts are kept.
%%   - Critical state that is not valid (the domain's valid/1) puts it in
%%     safe_hold (SAT-010).
%%   - A command is accepted only for the current state_version, before its
%%     deadline, from the current manager epoch, and not in safe_hold unless
%%     it is essential (SAT-006); an action the domain declares commuting
%%     (unversioned_actions/0) may come without a version, and is decided at
%%     the current one. Its outcome and the resulting version are
%%     recorded (SAT-007). A repeated idempotency key returns the first
%%     outcome and repeats no effect (§14.5).
%%
%%   - Its state changes only through the domain's advance/3: on each step of
%%     the simulation clock its partition's stepper sends {advance, ToNs,
%%     ClockEpoch}; the domain computes the state at ToNs and checks it, and
%%     only then the owner commits it as its next version (SIM-008, §8.3). A
%%     step from an older clock epoch than one already seen is refused
%%     (CLK-001 fencing).
%%
%%   - Every actuation (the domain's actions/0) goes through the Safety
%%     Validator (ese_safety_shard) with a snapshot of this state
%%     (SAFE-001). The domain's start_action/5 is called only from
%%     start_action/4 here, with the validator's approved decision: no other
%%     path can (SAFE-INV-01, SAFE-005). A deferred actuation waits here (at
%%     most ?MAX_DEFERRED) and is decided again when fresh telemetry arrives,
%%     on the fresher state; the validator ends it if it waits too long
%%     ({deferral_ended, ...}). A validator that cannot be reached rejects it
%%     (validator_unavailable): it is never skipped.
%%
%% The only process an owner waits on is its Safety Validator shard, for an
%% actuation. No model, no store.
-module(ese_owner).
-behaviour(gen_server).

-export([start_link/2]).
-export([init/1, handle_continue/2, handle_call/3, handle_cast/2, handle_info/2]).

-record(o, {
    id                 :: binary(),
    mod                :: module(),                       %% its domain: an ese_entity
    d                  :: term(),                         %% the domain's state
    lifecycle = initializing :: provisioned | initializing | active | degraded | safe_hold | retiring,
    version = 0        :: non_neg_integer(),
    epoch = 0          :: non_neg_integer(),              %% manager epoch it obeys
    sim_ns = 0         :: integer(),
    clock_epoch = 0    :: non_neg_integer(),
    cluster_mgr        :: undefined | binary(),           %% its manager, for summaries
    objective          :: undefined | map(),              %% its current goal
    last_telemetry_ns = 0 :: integer(),
    deferred = []      :: [{binary(), map(), pid() | undefined}],  %% {CommandId, Envelope, ReplyTo}
    snapshot_ns = 0    :: integer(),                      %% simulation time of the last snapshot
    alerts = []        :: [{atom(), integer(), integer()}],  %% {Key, FirstSeenNs, LastSeenNs}
    recent = []        :: [{binary(), map()}],            %% {IdempotencyKey, Outcome}, newest first
    last_command       :: undefined | {binary(), atom()}
}).

%% a cache of the last few outcomes: the store's ledger answers every duplicate
%% exactly, so this only saves a lookup; at 16 entries it cost ~2.4 KB more per
%% owner at 100,000 satellites
-define(MAX_RECENT, 4).
-define(MAX_DEFERRED, 4).

%% -- API ----------------------------------------------------------------------

%% Spec: #{id, sim_ns, cluster_mgr, manager_epoch, and the domain's own}, or
%% {restore, Id}. The calls (telemetry, command, status, ...) are the domain
%% module's API, which sends them here.
start_link(Mod, Spec) -> gen_server:start_link(?MODULE, {Mod, Spec}, []).

%% -- gen_server ---------------------------------------------------------------

%% A new entity from its spec, or {restore, Id}: its last committed state from
%% the store, after a crash (REC-002). A restored owner first catches up with
%% the clock's committed time, through its domain, before it handles any
%% message: no command is ever judged against its older time.
init({_Mod, {restore, Id}}) ->
    case ese:register(Id, self()) of
        ok ->
            case ese_store:snapshot(Id) of
                {ok, {ese_v1, O}} -> {ok, O#o{deferred = [], recent = []}, {continue, catch_up}};
                none -> {stop, {no_snapshot, Id}}
            end;
        {error, already_running} -> {stop, {already_running, Id}}
    end;
init({Mod, #{id := Id} = Spec}) ->
    case ese:register(Id, self()) of
        ok ->
            {ok, D} = Mod:init(Spec),
            O = evaluate(#o{id = Id, mod = Mod, d = D, lifecycle = active, sim_ns = maps:get(sim_ns, Spec, 0),
                            cluster_mgr = maps:get(cluster_mgr, Spec, undefined),
                            epoch = maps:get(manager_epoch, Spec, 0)}),
            ok = store(O, undefined),
            {ok, O};
        {error, already_running} -> {stop, {already_running, Id}}
    end.

handle_continue(catch_up, O) ->
    case catch ese_clock:now() of
        #{sim_ns := T, clock_epoch := E} when T > O#o.sim_ns ->
            {_, O1} = advance(T, E, O),
            {noreply, O1};
        _ ->
            {noreply, O}
    end.

handle_call({telemetry, Sample}, _From, O) ->
    ese_metrics:incr(telemetry),
    case apply_telemetry(Sample, O) of
        {stale, O1} -> {reply, {ignored, stale}, O1};
        O1 -> {reply, ok, O1}
    end;
handle_call({fault, Fault}, _From, #o{mod = Mod, d = D} = O) ->
    O1 = evaluate(O#o{d = Mod:fault(Fault, D), version = O#o.version + 1}),
    ok = store(O1, undefined),
    {reply, ok, O1};
handle_call({command, Env}, _From, O) ->
    T0 = erlang:monotonic_time(microsecond),
    {Reply, O1} = handle_command(Env, undefined, O),
    command_done(T0),
    {reply, Reply, O1};
handle_call(status, _From, O) ->
    {reply, summary(O), O};
handle_call(hot_state, _From, O) ->
    {reply, term_to_binary(O), O};
handle_call(physics_state, _From, #o{mod = Mod, d = D} = O) ->
    {reply, maps:merge(Mod:physics_state(D), #{sim_ns => O#o.sim_ns, state_version => O#o.version}), O};
handle_call(_Req, _From, O) ->
    {reply, {error, unknown_request}, O}.

handle_cast({telemetry, Sample}, O) ->
    ese_metrics:incr(telemetry),
    case apply_telemetry(Sample, O) of
        {stale, O1} -> {noreply, O1};
        O1 -> {noreply, O1}
    end;
handle_cast({command, Env, ReplyTo}, O) ->
    %% a command from a manager: the outcome goes back as a message (§14.4)
    T0 = erlang:monotonic_time(microsecond),
    {{Status, _}, O1} = handle_command(Env, ReplyTo, O),
    command_done(T0),
    %% a deferred command is answered when it is finally decided
    Status =:= deferred orelse (ReplyTo ! {command_ack, maps:get(command_id, Env), Status}),
    {noreply, O1};
%% its manager started again with a newer epoch (earlier epochs refused from
%% now on), or another manager took it over (its own epoch counts from now on)
handle_cast({membership, Mgr, Epoch}, #o{cluster_mgr = Cur, epoch = E} = O) when Mgr =/= Cur; Epoch >= E ->
    O1 = O#o{cluster_mgr = Mgr, epoch = Epoch},
    ok = store(O1, undefined),
    {noreply, O1};
handle_cast({membership, _, _}, O) ->
    {noreply, O};
handle_cast({deferral_ended, Cmd, Why}, #o{deferred = Df} = O) ->
    case lists:keytake(Cmd, 1, Df) of
        {value, {_, Env, ReplyTo}, Df1} ->
            Outcome = #{command_id => Cmd, status => rejected, reason_codes => [Why],
                        observed_state_version => O#o.version, sim_ns => O#o.sim_ns},
            {noreply, finalize(Env, ReplyTo, rejected, Outcome, O#o{deferred = Df1})};
        false ->
            {noreply, O}
    end;
handle_cast({advance, To, Epoch, From, Ref}, O) ->
    T0 = erlang:monotonic_time(microsecond),
    {Outcome, O1} = advance(To, Epoch, O),
    ese_metrics:incr(advance),
    ese_metrics:observe(advance_us, erlang:monotonic_time(microsecond) - T0),
    From ! {advanced, Ref, self(), Outcome},
    report(O1),
    %% with eagent owners, its readings to its owner agent
    ok = ese_eagent:record_readings(ctx(O1), O1#o.d),
    %% idle until the next step: hibernating compacts the heap the physics
    %% left garbage in (without it an owner grows to ~32 KB in a simulation)
    {noreply, O1, hibernate};
handle_cast(_Msg, O) ->
    {noreply, O}.

handle_info(_Info, O) ->
    {noreply, O}.

ctx(O) ->
    #{id => O#o.id, version => O#o.version, epoch => O#o.epoch, sim_ns => O#o.sim_ns, lifecycle => O#o.lifecycle,
      objective => O#o.objective, cluster_mgr => O#o.cluster_mgr}.

%% -- telemetry and health -------------------------------------------------------

%% A sample is stamped with its own simulation time; it never moves the owner's
%% time, which only its domain's advance moves. One older than the last sample is stale.
apply_telemetry(#{sim_ns := T}, #o{last_telemetry_ns = Last} = O) when T < Last ->
    {stale, O};
apply_telemetry(Sample, #o{mod = Mod, d = D} = O) ->
    T = maps:get(sim_ns, Sample, O#o.sim_ns),
    O1 = O#o{last_telemetry_ns = max(O#o.last_telemetry_ns, T), d = Mod:telemetry(Sample, D)},
    redecide(evaluate(O1#o{version = O#o.version + 1})).

%% The limits, the alerts they raise or clear, and safe_hold on invalid state.
evaluate(#o{sim_ns = Now, mod = Mod, d = D} = O) ->
    Violated = Mod:limits(D),
    Kept = [A || {K, _, _} = A <- O#o.alerts, lists:member(K, Violated)],
    Seen = [{K, F, Now} || {K, F, _} <- Kept],
    New = [{K, Now, Now} || K <- Violated, not lists:keymember(K, 1, Kept)],
    Alerts = lists:sublist(Seen ++ New, maps:get(max_active_alerts, ese_limits:get())),
    Lifecycle = case Mod:valid(D) of
        false -> safe_hold;
        true when O#o.lifecycle =:= safe_hold -> safe_hold;     %% leaves only by a resume command
        true when Alerts =/= [] -> degraded;
        true -> active
    end,
    %% events on a change only (ese_events)
    [ese_events:emit(alert_raised, Mod:severity(K), [O#o.id], #{alert => K}) || {K, _, _} <- New],
    [ese_events:emit(alert_cleared, info, [O#o.id], #{alert => K})
     || {K, _, _} <- O#o.alerts, not lists:keymember(K, 1, Kept)],
    _ = Lifecycle =/= O#o.lifecycle andalso
        ese_events:emit(lifecycle_changed, case Lifecycle of active -> info; _ -> warning end, [O#o.id],
                          #{from => O#o.lifecycle, to => Lifecycle}),
    O#o{alerts = Alerts, lifecycle = Lifecycle}.

%% The summary its cluster manager aggregates (§14.3 TelemetrySummary): the
%% lifecycle counts here, the domain's figures beside them. The domain's report
%% also gives its readings to its agent, whether or not it has a cluster manager.
report(#o{mod = Mod, d = D, cluster_mgr = undefined} = O) ->
    _ = Mod:report(ctx(O), D),
    ok;
report(#o{mod = Mod, d = D, cluster_mgr = M, id = Id, sim_ns = T} = O) ->
    L = O#o.lifecycle,
    Agg = maps:merge(Mod:report(ctx(O), D),
                     #{n => 1, active => one(L =:= active), degraded => one(L =:= degraded),
                       safe_hold => one(L =:= safe_hold),
                       other => one(not lists:member(L, [active, degraded, safe_hold])),
                       alerts => length(O#o.alerts), alert_kinds => maps:from_list([{K, 1} || {K, _, _} <- O#o.alerts])}),
    ese_metrics:incr(summary),
    ese_mgr:summary(M, Id, T, Agg).

command_done(T0) ->
    ese_metrics:incr(command),
    ese_metrics:observe(command_us, erlang:monotonic_time(microsecond) - T0).

one(true) -> 1;
one(false) -> 0.

%% -- the steps --------------------------------------------------------------------

advance(_To, Epoch, #o{clock_epoch = Seen} = O) when Epoch < Seen ->
    {stale_clock, O};
advance(To, _Epoch, #o{sim_ns = Now} = O) when To < Now ->
    {behind, O};
advance(To, Epoch, #o{sim_ns = To} = O) ->
    %% already there: a repeated step changes nothing
    {ok, O#o{clock_epoch = max(Epoch, O#o.clock_epoch)}};
advance(To, Epoch, #o{lifecycle = safe_hold, mod = Mod, d = D} = O) ->
    %% held: it still moves, but nothing actuates
    commit(To, Epoch, O#o{d = Mod:hold(D)});
advance(To, Epoch, O) ->
    commit(To, Epoch, O).

commit(To, Epoch, #o{mod = Mod, d = D, version = V} = O) ->
    case Mod:advance(ctx(O), To, D) of
        {St, D1} when St =/= failed ->
            O1 = evaluate(O#o{d = D1, sim_ns = To, clock_epoch = Epoch, version = V + 1}),
            {St, maybe_snapshot(step_actions(O1))};
        {failed, Why} ->
            %% the result is not one this owner can commit: nothing changes but its health
            logger:warning("[ese_owner] ~s: state not committed: ~0p", [O#o.id, Why]),
            {failed, O#o{lifecycle = safe_hold, clock_epoch = Epoch}}
    end.

%% -- procedures (§15, SAT-008) ------------------------------------------------------
%%
%% After each step the domain may propose actions of the procedures it runs
%% (ese_procedures: the version in use, a canary, a shadow evaluated beside
%% it). Each goes through the Safety Validator like any other actuation
%% (SAFE-005); what it led to is reported to the procedure registry (LRN, §15.4).
step_actions(#o{mod = Mod, d = D} = O) ->
    lists:foldl(fun execute/2, O, Mod:step_actions(ctx(O), D)).

execute(#{procedure := Id, version := V, key := Key, type := Type, payload := P} = A, O) ->
    Env = #{command_id => Key, idempotency_key => Key, type => Type, expected_state_version => O#o.version,
            source_epoch => O#o.epoch, deadline_sim_ns => O#o.sim_ns + 60_000_000_000, payload => P},
    Base = #{command_id => Key, observed_state_version => O#o.version, sim_ns => O#o.sim_ns},
    ese_metrics:incr(procedure),
    Ctx = #{sat => O#o.id, cluster => O#o.cluster_mgr},
    case validated(Env, undefined, Base, O) of
        {accepted, Outcome, O1} ->
            ok = store(O1, {Key, Outcome, O1#o.sim_ns + 60_000_000_000}),
            ese_procedures:report(Id, V, accepted, Ctx),
            _ = case A of
                #{event := {Name, E}} -> ese_events:emit(Name, info, [O#o.id], E);
                _ -> ok
            end,
            O1;
        {deferred, _, O1} ->
            ese_procedures:report(Id, V, deferred, Ctx),
            O1;
        {rejected, #{reason_codes := Rs}, O1} ->
            ese_procedures:report(Id, V, {rejected, Rs}, Ctx),
            rejected(A, Rs, O1)
    end.

%% A proposed action the Safety Validator refused, told to the domain when it
%% wants to know (the optional action_rejected/4): it may change its state on it,
%% as a version of its own.
rejected(A, Rs, #o{mod = Mod, d = D} = O) ->
    case erlang:function_exported(Mod, action_rejected, 4) of
        true ->
            O1 = evaluate(O#o{d = Mod:action_rejected(ctx(O), A, Rs, D), version = O#o.version + 1}),
            ok = store(O1, undefined),
            O1;
        false -> O
    end.

%% A snapshot every snapshot_interval_s of simulation time (default 300 s): a
%% restored owner replays at most that much, deterministically.
maybe_snapshot(#o{sim_ns = T, snapshot_ns = Last} = O) ->
    case T - Last >= application:get_env(ese, snapshot_interval_s, 300) * 1_000_000_000 of
        true -> O1 = O#o{snapshot_ns = T}, ok = store(O1, undefined), O1;
        false -> O
    end.

%% -- commands -------------------------------------------------------------------

%% A command's key is looked up in the recent ones, then in the store's
%% ledger, which outlives restarts and keeps every outcome until the command's
%% deadline has passed: a repeat never has a second effect (§14.5).
handle_command(#{idempotency_key := Key} = Env, ReplyTo, #o{recent = Recent} = O) ->
    Known = case lists:keyfind(Key, 1, Recent) of
        {_, Out} -> {ok, Out};
        false -> ese_store:outcome(O#o.id, Key)
    end,
    case Known of
        {ok, Outcome} -> {{duplicate, Outcome}, O};          %% no effect repeated
        none ->
            {Status, Outcome, O1} = decide(Env, ReplyTo, O),
            %% the commands that change the entity; goals (frequent, from managers) are not events
            Type = maps:get(type, Env, undefined),
            _ = Type =/= set_goal andalso
                ese_events:emit(command_decided, case Status of accepted -> info; _ -> warning end, [O#o.id],
                                  maps:merge(#{command_id => maps:get(command_id, Env, null), type => Type, status => Status,
                                               reason_codes => maps:get(reason_codes, Outcome, [])},
                                             maps:with([direction, duration_s, start_ns], maps:get(payload, Env, #{})))),
            Recent1 = lists:sublist([{Key, Outcome} | Recent], ?MAX_RECENT),
            O2 = O1#o{recent = Recent1, last_command = {maps:get(command_id, Env), Status}},
            %% the effect and its record are stored together, before the answer
            _ = case Status of
                deferred -> ok;
                _ -> store(O2, {Key, Outcome, maps:get(deadline_sim_ns, Env, O2#o.sim_ns)})
            end,
            {{Status, Outcome}, O2}
    end.

%% The state as committed, and a command's outcome with it (ese_store).
store(O, Cmd) ->
    ese_store:put(O#o.id, {ese_v1, O#o{deferred = [], recent = []}}, Cmd).

decide(#{type := Type, source_epoch := Epoch, deadline_sim_ns := Deadline, command_id := Cmd} = Env, ReplyTo,
       #o{mod = Mod} = O) ->
    %% a goal changes no physical state and may come without a version; an actuation may not, unless
    %% the domain says it commutes (unversioned_actions/0): it is then decided at the current version
    Unversioned = not is_map_key(expected_state_version, Env) andalso lists:member(Type, ese_entity:unversioned(Mod)),
    Expected = case Unversioned of
        true -> O#o.version;
        false -> maps:get(expected_state_version, Env, undefined)
    end,
    Actions = Mod:actions(),
    Reasons = [R || {R, true} <- [
        {version_required, Expected =:= undefined andalso Type =/= set_goal},
        {stale_state_version, Expected =/= undefined andalso Expected =/= O#o.version},
        {not_my_manager, not_my_manager(Env, O)},
        {obsolete_epoch, Epoch < O#o.epoch andalso not not_my_manager(Env, O)},
        {command_expired, Deadline < O#o.sim_ns},
        %% the ledger keeps an outcome until its deadline: a bounded horizon keeps it bounded
        {deadline_too_far, Deadline > O#o.sim_ns + horizon_ns()},
        {safe_hold, O#o.lifecycle =:= safe_hold andalso not essential(Type)},
        {unknown_command, not lists:member(Type, [set_goal, safe_hold, resume | Actions])}]],
    Base = #{command_id => Cmd, observed_state_version => O#o.version, sim_ns => O#o.sim_ns},
    case Reasons of
        [] ->
            case lists:member(Type, Actions) of
                true ->
                    validated(Env#{expected_state_version => Expected}, ReplyTo, Base, O);
                false ->
                    O1 = effect(Type, maps:get(payload, Env, #{}), O#o{epoch = max(Epoch, O#o.epoch)}),
                    O2 = evaluate(O1#o{version = O#o.version + 1}),
                    {accepted, Base#{status => accepted, state_version => O2#o.version}, O2}
            end;
        _ ->
            {rejected, Base#{status => rejected, reason_codes => Reasons}, O}
    end;
decide(#{command_id := Cmd}, _ReplyTo, O) ->
    {rejected, #{command_id => Cmd, status => rejected, reason_codes => [malformed]}, O}.

horizon_ns() -> application:get_env(ese, command_horizon_s, 3600) * 1_000_000_000.

%% A command naming the manager that sent it must come from the entity's own
%% manager: after a transfer, the old one's commands are refused, whatever its epoch.
not_my_manager(#{source_id := Src}, #o{cluster_mgr = M}) when M =/= undefined -> Src =/= M;
not_my_manager(_, _) -> false.

essential(safe_hold) -> true;
essential(resume) -> true;
essential(_) -> false.

effect(safe_hold, _, #o{mod = Mod, d = D} = O) -> O#o{lifecycle = safe_hold, d = Mod:hold(D)};
effect(resume, _, #o{mod = Mod, d = D} = O) ->
    case Mod:valid(D) of
        true -> O#o{lifecycle = active};            %% evaluate/1 sets degraded if alerts remain
        false -> O
    end;
%% a goal that only asks to be acknowledged (a liveness check) leaves the objective as it is
effect(set_goal, #{goal_type := acknowledge}, O) -> O;
effect(set_goal, P, O) -> O#o{objective = P}.

%% -- the Safety Validator ---------------------------------------------------------

validated(#{command_id := Cmd, type := Type, source_epoch := Epoch} = Env, ReplyTo, Base, O) ->
    Req = #{command_id => Cmd, sat_id => O#o.id, type => Type, payload => maps:get(payload, Env, #{}),
            expected_state_version => maps:get(expected_state_version, Env), source_epoch => Epoch,
            deadline_sim_ns => maps:get(deadline_sim_ns, Env),
            state => snapshot(Type, maps:get(payload, Env, #{}), O)},
    Key = case O#o.cluster_mgr of
        undefined -> O#o.id;
        M -> case erlang:function_exported(O#o.mod, validator_route, 0) andalso (O#o.mod):validator_route() of
                 entity -> O#o.id;
                 _ -> M
             end
    end,
    Verdict = try ese_safety_shard:validate(Key, Req)
              catch _:_ -> #{decision => rejected, reason_codes => [validator_unavailable], policy_version => null}
              end,
    Out = Base#{decision => maps:get(decision, Verdict), policy_version => maps:get(policy_version, Verdict),
                reason_codes => maps:get(reason_codes, Verdict), figures => maps:get(figures, Verdict, #{})},
    case Verdict of
        #{decision := approved} ->
            O1 = start_action(Verdict, Type, maps:get(payload, Env), O#o{epoch = max(Epoch, O#o.epoch)}),
            O2 = evaluate(O1#o{version = O#o.version + 1}),
            {accepted, Out#{status => accepted, state_version => O2#o.version}, O2};
        #{decision := deferred} ->
            Df = lists:keydelete(Cmd, 1, O#o.deferred),
            case length(Df) >= ?MAX_DEFERRED of
                true -> {rejected, Out#{status => rejected, reason_codes => [too_many_deferred]}, O};
                false -> {deferred, Out#{status => deferred}, O#o{deferred = Df ++ [{Cmd, Env, ReplyTo}]}}
            end;
        _ ->
            {rejected, Out#{status => rejected}, O}
    end.

%% The one place an actuation starts: only with an approved decision.
start_action(#{decision := approved} = Verdict, Type, Payload, #o{mod = Mod, d = D} = O) ->
    O#o{d = Mod:start_action(Verdict, Type, Payload, ctx(O), D)}.

%% What the validator decides on: the domain's state for this action (its optional
%% validator_state/3), else its whole validator_state/1.
snapshot(Type, Payload, #o{mod = Mod, d = D} = O) ->
    Own = case erlang:function_exported(Mod, validator_state, 3) of
        true -> Mod:validator_state(Type, Payload, D);
        false -> Mod:validator_state(D)
    end,
    maps:merge(Own,
               #{version => O#o.version, epoch => O#o.epoch, lifecycle => O#o.lifecycle, sim_ns => O#o.sim_ns,
                 last_telemetry_ns => O#o.last_telemetry_ns}).

%% Fresh telemetry: deferred actuations are decided again. Each was checked
%% against its version when it came; it is now decided on the fresher state.
redecide(#o{deferred = []} = O) -> O;
redecide(#o{deferred = Df} = O) ->
    lists:foldl(fun({Cmd, Env, ReplyTo}, Acc) ->
                    Base = #{command_id => Cmd, observed_state_version => Acc#o.version, sim_ns => Acc#o.sim_ns},
                    Acc0 = Acc#o{deferred = lists:keydelete(Cmd, 1, Acc#o.deferred)},
                    case validated(Env#{expected_state_version => Acc#o.version}, ReplyTo, Base, Acc0) of
                        {deferred, _, Acc1} -> Acc1;
                        {Status, Outcome, Acc1} -> finalize(Env, ReplyTo, Status, Outcome, Acc1)
                    end
                end, O, Df).

%% A deferred command's final outcome: recorded for its idempotency key, and
%% sent to whoever is waiting for it.
finalize(#{idempotency_key := Key, command_id := Cmd} = Env, ReplyTo, Status, Outcome, O) ->
    O1 = O#o{recent = lists:keystore(Key, 1, O#o.recent, {Key, Outcome}), last_command = {Cmd, Status}},
    ok = store(O1, {Key, Outcome, maps:get(deadline_sim_ns, Env, O1#o.sim_ns)}),
    is_pid(ReplyTo) andalso (ReplyTo ! {command_ack, Cmd, Status}),
    O1.

%% -- views ----------------------------------------------------------------------

summary(#o{mod = Mod, d = D} = O) ->
    maps:merge(Mod:summary(D),
               #{id => O#o.id, lifecycle => O#o.lifecycle, state_version => O#o.version, manager_epoch => O#o.epoch,
                 sim_ns => O#o.sim_ns, alerts => [K || {K, _, _} <- O#o.alerts],
                 cluster_mgr => O#o.cluster_mgr, objective => O#o.objective,
                 deferred => [C || {C, _, _} <- O#o.deferred],
                 last_command => O#o.last_command}).
