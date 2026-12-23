%% ese_clock.erl
%% The simulation clock of one run (specification §10.1, §10.2, §23.4): the
%% only authority that advances simulation time.
%%
%% Time is integer nanoseconds from the run's UTC reference epoch (sim_ns);
%% wall-clock time is never derived from it, nor it from wall time (SIM-002).
%%
%% One clock per run (CLK-001): it registers globally as {ese_clock, RunId},
%% so a second one in the same cluster refuses to start, and every start of a
%% run increments its clock_epoch. With a checkpoint file, a restarted clock
%% resumes from the last committed step with the next epoch; owners refuse
%% steps from an older epoch than one they have seen, which fences a clock
%% that lost its authority.
%%
%% A step: the clock picks the next time (the next multiple of step_ns, or an
%% earlier scheduled event), sends {step, ...} to every partition's stepper
%% and waits until all of them report that their owners have reached it (the
%% barrier, §23.2). Then it delivers the events scheduled at that time, in
%% the order (sim_ns, priority, source partition, event id) (CLK-002), each one
%% completing before the next starts, and only then goes on.
%%
%% Modes (SIM-001):
%%   event_driven   the next step starts as soon as the last one is complete
%%   accelerated    simulation time runs at `rate` times wall time, at most
%%   realtime       accelerated with rate 1
%% Started paused; run/0, pause/0 and step/1 control it.
-module(ese_clock).
-behaviour(gen_server).

-export([start_link/1, run/0, pause/0, step/1, now/0, info/0, schedule/1, stop/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(NAME, ?MODULE).
-define(NOW, ese_clock_now).

%% Opts: run_id (binary), mode (event_driven | accelerated | realtime),
%% step_ns (integer, default 30 s), rate (accelerated: sim s per wall s),
%% reference_epoch_utc (binary), checkpoint (file name | undefined),
%% start_ns (default 0; a checkpoint's wins), on_step ([{M, F, A}], default []).
%%
%% The committed time is also published in an ETS table (now/0 reads it without a call,
%% so code the clock runs, an event or a hook, may ask for the time). After each step's
%% events the on_step hooks run, in the clock's process, as apply(M, F, [SimNs | A]):
%% the managers of a repeatable run do their work there, at the step's time, while time
%% waits (with a wall-time tick they acted at whatever simulated time it was, and runs
%% with the same settings differed: a misfire's peak 353 m on one run, 654 m on another).
start_link(Opts) -> gen_server:start_link({local, ?NAME}, ?MODULE, Opts, []).

run() -> gen_server:call(?NAME, run).
pause() -> gen_server:call(?NAME, pause).
%% Run N steps and return when they are complete.
step(N) -> gen_server:call(?NAME, {step, N}, infinity).
now() ->
    try ets:lookup(?NOW, now) of
        [{now, T, E}] -> #{sim_ns => T, clock_epoch => E};
        [] -> gen_server:call(?NAME, now)
    catch error:badarg -> gen_server:call(?NAME, now)
    end.
info() -> gen_server:call(?NAME, info).
stop() -> gen_server:stop(?NAME).

%% Event: #{sim_ns, priority (lower first), partition, event_id, mfa => {M, F, A}}.
%% It is applied, in the clock's process, when the run reaches sim_ns.
schedule(#{sim_ns := _, priority := _, partition := _, event_id := _, mfa := {_, _, _}} = Ev) ->
    gen_server:call(?NAME, {schedule, Ev}).

%% -- gen_server ---------------------------------------------------------------

init(#{run_id := RunId} = Opts) ->
    case global:register_name({ese_clock, RunId}, self()) of
        no -> {stop, {already_running, RunId}};
        yes ->
            Cp = maps:get(checkpoint, Opts, undefined),
            case read_checkpoint(Cp, RunId) of
                {error, Why} ->
                    %% fail closed: a checkpoint that cannot be trusted never means "start from zero"
                    {stop, Why};
                Found ->
                    init_from(Found, RunId, Cp, Opts)
            end
    end.

init_from(Found, RunId, Cp, Opts) ->
            {Epoch, Start, StepId, Events} = case Found of
                {ok, #{clock_epoch := E, sim_ns := T, step_id := Sid, events := Evs}} ->
                    {E + 1, T, Sid, gb_trees:from_orddict(Evs)};
                none -> {1, maps:get(start_ns, Opts, 0), 0, gb_trees:empty()}
            end,
            Mode = maps:get(mode, Opts, event_driven),
            S = #{run_id => RunId, mode => Mode,
                  rate => case Mode of realtime -> 1.0; _ -> float(maps:get(rate, Opts, 60)) end,
                  step_ns => maps:get(step_ns, Opts, 30_000_000_000),
                  reference_epoch_utc => maps:get(reference_epoch_utc, Opts, <<"2026-12-04T00:00:00Z">>),
                  checkpoint => Cp, clock_epoch => Epoch, sim_ns => Start,
                  running => false, steps_left => 0, waiters => [],
                  step => undefined, step_id => StepId, events => Events,
                  pace => undefined, stats => #{steps => 0, step_us_total => 0, step_us_max => 0, quarantined => 0},
                  on_step => maps:get(on_step, Opts, [])},
            ok = write_checkpoint(S),
            ?NOW = ets:new(?NOW, [named_table, protected, {read_concurrency, true}]),
            {ok, publish(S)}.

publish(#{sim_ns := T, clock_epoch := E} = S) -> ets:insert(?NOW, {now, T, E}), S.

%% the hooks of a step, in order; one that fails is logged and the others still run
hooks(#{on_step := Hs, sim_ns := Now} = S) ->
    [try apply(M, F, [Now | A])
     catch C:E -> logger:warning("[ese_clock] on_step ~0p failed: ~0p:~0p", [{M, F}, C, E])
     end || {M, F, A} <- Hs],
    S.

handle_call(run, _From, S) -> {reply, ok, kick(S#{running := true, pace := pace_now(S)})};
handle_call(pause, _From, S) -> {reply, ok, S#{running := false, steps_left := 0}};
handle_call({step, N}, From, #{waiters := W} = S) when is_integer(N), N > 0 ->
    {noreply, kick(S#{steps_left := N, waiters := [From | W]})};
handle_call(now, _From, #{sim_ns := T, clock_epoch := E} = S) -> {reply, #{sim_ns => T, clock_epoch => E}, S};
handle_call(info, _From, S) ->
    {reply, maps:with([run_id, mode, rate, step_ns, clock_epoch, sim_ns, running, stats,
                       reference_epoch_utc], S), S};
handle_call({schedule, #{sim_ns := T} = Ev}, _From, #{sim_ns := Now, events := Evs} = S) when T > Now ->
    Key = {T, maps:get(priority, Ev), maps:get(partition, Ev), maps:get(event_id, Ev)},
    case gb_trees:is_defined(Key, Evs) of
        true -> {reply, {error, duplicate_event}, S};
        false ->
            S1 = S#{events := gb_trees:insert(Key, maps:get(mfa, Ev), Evs)},
            ok = write_checkpoint(S1),
            {reply, ok, S1}
    end;
handle_call({schedule, _}, _From, S) ->
    {reply, {error, in_the_past}, S}.

handle_cast({partition_done, N, Id, To, Report}, #{step := #{id := Id, to := To, waiting := W} = St} = S) ->
    W1 = maps:remove(N, W),
    St1 = St#{waiting := W1, reports := [Report | maps:get(reports, St)]},
    case map_size(W1) of
        0 -> {noreply, complete(S#{step := St1})};
        _ -> {noreply, S#{step := St1}}
    end;
handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info(next, S) -> {noreply, start_step(S)};
handle_info(_Info, S) -> {noreply, S}.

terminate(_Reason, S) ->
    try write_checkpoint(S)
    catch _:E -> logger:warning("[ese_clock] checkpoint not written at stop: ~0p", [E])
    end,
    ok.

%% -- stepping -------------------------------------------------------------------

%% Start a step if one should run and none is running.
kick(#{step := undefined} = S) ->
    case wants_step(S) of
        true -> self() ! next, S;
        false -> S
    end;
kick(S) -> S.

wants_step(#{running := R, steps_left := L}) -> R orelse L > 0.

start_step(#{step := undefined} = S) ->
    case wants_step(S) of
        false -> S;
        true ->
            #{sim_ns := Now, step_ns := Dt, events := Evs, step_id := Id0, clock_epoch := E} = S,
            %% steps stay on the grid of step_ns; an event between them adds a stop
            Boundary = (Now div Dt + 1) * Dt,
            To = case gb_trees:is_empty(Evs) of
                true -> Boundary;
                false -> {{T, _, _, _}, _} = gb_trees:smallest(Evs), min(Boundary, T)
            end,
            Id = Id0 + 1,
            Ns = lists:seq(0, ese:partitions() - 1),
            [gen_server:cast(ese_stepper:name(N), {step, Id, To, E, self()}) || N <- Ns],
            S#{step := #{id => Id, to => To, waiting => maps:from_keys(Ns, true), reports => [],
                         t0 => erlang:monotonic_time(microsecond)},
               step_id := Id}
    end;
start_step(S) -> S.

%% Every partition is at To: commit the time, deliver its events, go on.
%% Every partition reported. Time moves on only if each one's members all
%% advanced or were quarantined; a partition whose owners have seen a newer
%% clock epoch means this clock has lost its authority: it stops, and time
%% stays where it was.
complete(#{step := #{to := To, reports := Reports}} = S) ->
    case [R || #{status := fenced} = R <- Reports] of
        [] -> commit_step(S);
        _ ->
            logger:error("[ese_clock] fenced at ~p: owners have seen a newer clock epoch; stopping", [To]),
            [gen_server:reply(W, {error, fenced}) || W <- maps:get(waiters, S)],
            S#{step := undefined, running := false, steps_left := 0, waiters := [], fenced => true}
    end.

commit_step(#{step := #{to := To, reports := Reports, t0 := T0}, stats := St} = S) ->
    Us = erlang:monotonic_time(microsecond) - T0,
    Quarantined = lists:append([maps:get(quarantined, R) || R <- Reports]),
    S1 = hooks(deliver(publish(S#{sim_ns := To, step := undefined,
                    stats := St#{steps := maps:get(steps, St) + 1,
                                 step_us_total := maps:get(step_us_total, St) + Us,
                                 step_us_max := max(maps:get(step_us_max, St), Us),
                                 quarantined := maps:get(quarantined, St) + length(Quarantined),
                                 last_step => #{to => To, us => Us, quarantined => Quarantined,
                                                owners => lists:sum([maps:get(owners, R) || R <- Reports]),
                                                advanced => lists:sum([maps:get(advanced, R) || R <- Reports])}}}))),
    ok = write_checkpoint(S1),
    %% the Safety Validator's shards end deferrals that waited too long (SAFE-008)
    [gen_server:cast(ese_safety_shard:name(N), {tick, To}) || N <- lists:seq(0, ese:partitions() - 1)],
    %% command outcomes past their deadline leave the stores, every 10 steps (a scan of
    %% each store; an expired outcome staying a little longer is harmless, as an
    %% expired command is refused anyway)
    _ = case maps:get(steps, maps:get(stats, S1)) rem 10 of
        0 -> [ese_store:prune(N, To) || N <- lists:seq(0, ese:partitions() - 1)];
        _ -> ok
    end,
    S2 = case maps:get(steps_left, S1) of
        L when L > 0 -> S1#{steps_left := L - 1};
        _ -> S1
    end,
    S3 = case {maps:get(steps_left, S2), maps:get(waiters, S2)} of
        {0, [_ | _] = Ws} -> [gen_server:reply(W, {ok, maps:get(sim_ns, S2)}) || W <- Ws], S2#{waiters := []};
        _ -> S2
    end,
    pace(S3).

deliver(#{sim_ns := Now, events := Evs} = S) ->
    case gb_trees:is_empty(Evs) of
        true -> S;
        false ->
            case gb_trees:take_smallest(Evs) of
                {{T, _, _, _} = Key, {M, F, A}, Evs1} when T =< Now ->
                    try apply(M, F, A)
                    catch C:E -> logger:warning("[ese_clock] event ~0p failed: ~0p:~0p", [Key, C, E])
                    end,
                    deliver(S#{events := Evs1});
                _ -> S
            end
    end.

%% When the next step may start: now (event-driven, or steps asked for), or
%% when wall time has caught up with simulation time at the run's rate.
pace(#{mode := event_driven} = S) -> kick(S);
pace(#{steps_left := L} = S) when L > 0 -> kick(S);
pace(#{running := false} = S) -> S;
pace(#{pace := {Wall0, Sim0}, sim_ns := Now, rate := Rate} = S) ->
    Due = Wall0 + round((Now - Sim0) / 1.0e6 / Rate),
    Wait = max(0, Due - erlang:monotonic_time(millisecond)),
    erlang:send_after(Wait, self(), next),
    S.

pace_now(#{sim_ns := Now}) -> {erlang:monotonic_time(millisecond), Now}.

%% -- checkpoint -------------------------------------------------------------------
%%
%% Written after every step and every scheduled event, atomically (a temporary
%% file renamed over the old one): format version, the run, the clock epoch,
%% the committed time (every partition's watermark, since a step commits only
%% when all partitions reached it), the step id, the settings, and every event
%% still to come. A SHA-256 over the contents is checked when it is read.
%% There is no durable event log yet, so no log position to record.

-define(CP_VERSION, 2).

read_checkpoint(undefined, _RunId) -> none;
read_checkpoint(File, RunId) ->
    case file:read_file(File) of
        {error, enoent} -> none;
        {error, Why} -> {error, {checkpoint_unreadable, File, Why}};
        {ok, <<Hash:32/binary, Body/binary>>} ->
            case crypto:hash(sha256, Body) =:= Hash andalso safe_decode(Body) of
                {swarm_clock_checkpoint, ?CP_VERSION, #{run_id := RunId} = Cp} -> {ok, Cp};
                {swarm_clock_checkpoint, ?CP_VERSION, #{run_id := Other}} -> {error, {checkpoint_of_another_run, Other}};
                {swarm_clock_checkpoint, V, _} -> {error, {checkpoint_version, V}};
                _ -> {error, {corrupt_checkpoint, File}}
            end;
        {ok, _} -> {error, {corrupt_checkpoint, File}}
    end.

%% (The checkpoint's tag is still swarm_clock_checkpoint, as before eSE had its name: checkpoints
%% written then stay readable.)
safe_decode(Body) ->
    try binary_to_term(Body, [safe]) catch _:_ -> corrupt end.

write_checkpoint(#{checkpoint := undefined}) -> ok;
write_checkpoint(#{checkpoint := File, events := Evs, sim_ns := T} = S) ->
    Cp = (maps:with([run_id, clock_epoch, sim_ns, mode, rate, step_ns, reference_epoch_utc, step_id], S))#{
             events => gb_trees:to_list(Evs), watermark_ns => T, written_wall_ms => erlang:system_time(millisecond)},
    Body = term_to_binary({swarm_clock_checkpoint, ?CP_VERSION, Cp}),
    Tmp = File ++ ".tmp",
    ok = file:write_file(Tmp, [crypto:hash(sha256, Body), Body]),
    file:rename(Tmp, File).
