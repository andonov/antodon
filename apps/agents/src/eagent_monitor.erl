%% eagent_monitor.erl
%% Proactive monitoring: every instance watches its own target on a
%% schedule and calls the model only when something is wrong.
%%
%% A check cycle per instance, every monitor.every_minutes:
%%   metrics   each profile metric with a normal range (min / max) is
%%             summarised over the last monitor.window_minutes
%%             (device_metrics); the last value outside the range is
%%             abnormal. No model, works before anything is learned.
%%   checks    monitor.checks, routine requests ("pressure now?"), run through
%%             the pipeline in monitor mode (eagent_chat): answered from a
%%             trusted procedure without the model, skipped while not learned
%%             yet; a replay that finds something abnormal escalates to the
%%             model, and its answer is the analysis. A check with nothing
%%             learned (or only a retired procedure) is put to the model once,
%%             at most hourly, as requester "monitor:check": that run is
%%             learned like any request and trusted once its outcome scores,
%%             so the check then runs without the model.
%% Findings (kind finding, raised by another part of a product through
%% raise/3: a detection, an inspection) are alerts too: one per instance and
%% key; the same finding again adds an occurrence (count, last seen, the
%% newest evidence, the higher severity) instead of a second alert. A person
%% judges one with verdict/4: true_positive keeps it open, false_positive or
%% benign resolves it; either way an alert.verdict event says who and why.
%%
%% An abnormal result opens an alert (one per instance and check); a normal
%% one later resolves it. No data or not learned yet changes nothing. When a
%% metric alert opens, the instance's model is asked once what is going on
%% and what to do (monitor.analyze, default true), at most once per check per
%% monitor.cooldown_minutes. Alerts go out on MQTT
%% (eagent/alerts/<instance>) when the bridge runs, and are listed by
%% alerts/1 (dashboard, GET /api/eagents/alerts).
%%
%% Profile setting `monitor` (device_profiles validates it), all optional:
%%   enabled (default: true when a metric has a range), every_minutes (5),
%%   window_minutes (10), checks ([]), analyze (true), cooldown_minutes (60),
%%   judge (last: the last value decides, as for a device's pressure; window:
%%   any value of the window outside the range does, as for a burst of failed
%%   logins that is over before the next check).
%%
%% Alerts are kept in ETS and snapshotted to AGENTS_STATS_DIR
%% (eagent_alerts.ets), resolved ones for 30 days.
%%
%% The schedule: the monitor keeps each instance's next check time itself
%% (an ordered set of {NextAt, Id}), seeded once from device_profiles when it
%% starts and told by device_profiles when an instance is added, changed or
%% deleted (changed/1, deleted/1). A tick every second starts the checks that
%% are due, at most monitor_max_starts_per_tick per tick and
%% monitor_max_running at once (agents app env). An instance's first check
%% falls at its own point in the first minute (monitor_spread_ms; a hash of
%% its id), and each
%% next one every_minutes after the last, so the checks of many instances
%% spread evenly over time instead of all starting on the same tick. Nothing
%% in a tick or a check's result scans all instances or all alerts.
-module(eagent_monitor).
-behaviour(gen_server).

-export([start_link/0, check_now/1, alerts/1, ack/2, status/1, settings/1, forget/1, raise/3, clear/2, verdict/4]).
-export([changed/1, deleted/1]).            %% from device_profiles
-export([metric_state/2, metric_state/3, transitions/3]).   %% pure, for tests
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(OPEN, eagent_alerts_open).
-define(SAVE_DELAY_MS, 1000).
-define(TAB, eagent_alerts).                %% {AlertId, Alert}
-define(TICK_MS, 1_000).
-define(SPREAD_MS, 60_000).                 %% first checks spread over this
-define(MAX_STARTS_PER_TICK, 5_000).
-define(MAX_RUNNING, 20_000).
-define(SNAPSHOT_MS, 60_000).
-define(KEEP_RESOLVED_MS, 30 * 86_400_000).
-define(REQUESTER, <<"monitor">>).
-define(TEACH, eagent_monitor_teach).       %% {{Instance, Check}, LastAskedMs}
-define(TEACH_EVERY_MS, 3_600_000).

%% -- API ----------------------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Run one cycle for an instance now, in the caller; returns its results.
-spec check_now(binary()) -> {ok, [map()]} | {error, term()}.
check_now(Id) ->
    case catch device_profiles:get_profile(Id) of
        {ok, P} -> {ok, cycle(P)};
        _ -> {error, not_found}
    end.

%% Opts: status => open | all (default open), instance => Id | {prefix, P}.
-spec alerts(map()) -> [map()].
alerts(#{instance := Inst} = Opts) when is_binary(Inst) ->
    %% one instance's open alerts: from the index, not a scan of every alert
    case maps:get(status, Opts, open) of
        open ->
            lists:sort(fun(A, B) -> maps:get(opened_at, A) >= maps:get(opened_at, B) end,
                       [A || {_, AId} <- catch_list(fun() -> ets:lookup(?OPEN, Inst) end),
                             {_, #{status := St} = A} <- ets:lookup(?TAB, AId), St =/= <<"resolved">>]);
        _ -> alerts_scan(Opts)
    end;
alerts(Opts) -> alerts_scan(Opts).

alerts_scan(Opts) ->
    Status = maps:get(status, Opts, open),
    Inst = maps:get(instance, Opts, all),
    All = [A || {_, A} <- ets:tab2list(?TAB),
                eagent_scope:match(Inst, maps:get(instance, A)),
                Status =:= all orelse maps:get(status, A) =/= <<"resolved">>],
    lists:sort(fun(A, B) -> maps:get(opened_at, A) >= maps:get(opened_at, B) end, All).

%% A person has seen it (it stays open until the value is normal again).
-spec ack(binary(), binary() | null) -> {ok, map()} | {error, not_found}.
ack(AlertId, By) ->
    gen_server:call(?MODULE, {ack, AlertId, By}).

%% An instance is gone: its open alerts resolve, its last results go.
-spec forget(binary()) -> ok.
forget(Inst) ->
    gen_server:call(?MODULE, {forget, Inst}).

%% An instance was added or its profile changed: it is (re)scheduled.
-spec changed(binary()) -> ok.
changed(Id) -> cast_if_running({changed, Id}).

%% An instance was deleted: it leaves the schedule.
-spec deleted(binary()) -> ok.
deleted(Id) -> cast_if_running({deleted, Id}).

cast_if_running(Msg) ->
    case whereis(?MODULE) of
        undefined -> ok;
        _ -> gen_server:cast(?MODULE, Msg)
    end.

%% Last results per instance: #{Id => #{checked_at, next_at, results}}.
-spec status(binary() | all) -> map().
status(Inst) ->
    gen_server:call(?MODULE, {status, Inst}).

%% A profile's monitor settings with defaults filled in.
-spec settings(map()) -> map().
settings(P) ->
    M = case maps:get(<<"monitor">>, P, #{}) of X when is_map(X) -> X; _ -> #{} end,
    Ranged = [x || Mt <- maps:get(<<"metrics">>, P, []),
                   maps:is_key(<<"min">>, Mt) orelse maps:is_key(<<"max">>, Mt)],
    Checks = maps:get(<<"checks">>, M, []),
    #{enabled => maps:get(<<"enabled">>, M, Ranged =/= [] orelse Checks =/= []),
      every_ms => maps:get(<<"every_minutes">>, M, 5) * 60_000,
      window_ms => maps:get(<<"window_minutes">>, M, 10) * 60_000,
      checks => Checks,
      analyze => maps:get(<<"analyze">>, M, true),
      cooldown_ms => maps:get(<<"cooldown_minutes">>, M, 60) * 60_000,
      judge => case maps:get(<<"judge">>, M, <<"last">>) of <<"window">> -> window; _ -> last end}.

%% -- Pure helpers -------------------------------------------------------------

%% State of one ranged metric from its window summary.
-spec metric_state(map(), {ok, map()} | {error, term()}) -> map().
metric_state(M, Summary) -> metric_state(M, Summary, last).

%% last: the last value against the range; window: the window's highest and
%% lowest (a value out of range anywhere in it is abnormal, reported as the
%% value).
-spec metric_state(map(), {ok, map()} | {error, term()}, last | window) -> map().
metric_state(M, {ok, #{max := Max, min := Min} = S}, window) ->
    Lo = maps:get(<<"min">>, M, undefined),
    Hi = maps:get(<<"max">>, M, undefined),
    Value = if is_number(Hi), Max > Hi -> Max;
               is_number(Lo), Min < Lo -> Min;
               true -> maps:get(last, S)
            end,
    (metric_state(M, {ok, S#{last => Value}}, last))#{judge => window};
metric_state(#{<<"name">> := Name} = M, Summary, _Judge) ->
    Lo = maps:get(<<"min">>, M, undefined),
    Hi = maps:get(<<"max">>, M, undefined),
    Base = #{key => <<"metric:", Name/binary>>, kind => metric, metric => Name,
             unit => maps:get(<<"unit">>, M, null),
             min => null_if(Lo), max => null_if(Hi)},
    case Summary of
        {ok, #{last := Last} = S} ->
            Out = (is_number(Lo) andalso Last < Lo) orelse (is_number(Hi) andalso Last > Hi),
            Base#{state => case Out of true -> abnormal; false -> ok end, value => Last,
                  window => maps:with([min, max, mean, count], S)};
        _ ->
            Base#{state => no_data, value => null}
    end.

%% What a cycle's results do to the open alerts of an instance:
%% {ToOpen :: [Result], ToResolve :: [AlertId]}.
-spec transitions(binary(), [map()], [map()]) -> {[map()], [binary()]}.
transitions(Inst, Results, Open) ->
    OpenBy = maps:from_list([{maps:get(key, A), A} || A <- Open, maps:get(instance, A) =:= Inst]),
    ToOpen = [R || #{state := abnormal, key := K} = R <- Results, not maps:is_key(K, OpenBy)],
    ToResolve = [maps:get(id, maps:get(K, OpenBy)) || #{state := ok, key := K} <- Results, maps:is_key(K, OpenBy)],
    {ToOpen, ToResolve}.

%% -- gen_server ---------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),
    Dir = ets_snapshot:usable_dir(eagent_stats:dir()),
    _ = ets_snapshot:restore(?TAB, Dir, fun() ->
            ets:new(?TAB, [named_table, set, protected, {read_concurrency, true}]) end),
    %% open (not resolved) alerts by instance: a check's result and a health
    %% question look at one instance's open alerts, never scan every alert
    %% (resolved ones are kept 30 days; at 20,000 instances each of ~22,000 check
    %% results a minute scanned them all, satellite-swarm-eagents 2026-12-06)
    ets:new(?OPEN, [named_table, bag, protected, {read_concurrency, true}]),
    ets:insert(?OPEN, [{I, Id} || {Id, #{instance := I, status := St}} <- ets:tab2list(?TAB), St =/= <<"resolved">>]),
    ets:new(?TEACH, [named_table, set, public]),
    self() ! load,
    erlang:send_after(?TICK_MS, self(), tick),
    erlang:send_after(?SNAPSHOT_MS, self(), snapshot),
    {ok, #{dir => Dir, status => #{}, running => #{}, pids => #{}, last_analysis => #{},
           sched => gb_sets:empty(), next => #{}, save_timer => undefined}}.

handle_call({results, Id, Results, Settings}, _From, #{status := St} = S) ->
    Now = now_ms(),
    {ToOpen, ToResolve} = transitions(Id, Results, open_of(Id)),
    New = [open_alert(Id, R, Now) || R <- ToOpen],
    [resolve(AId, Now) || AId <- ToResolve],
    %% which new alerts get a model analysis (metric alerts, cooldown passed)
    {Analyze, LA} = lists:foldl(fun(#{id := AId, key := K, kind := metric}, {Acc, L}) ->
                            case maps:get(analyze, Settings) andalso
                                 Now - maps:get({Id, K}, L, 0) >= maps:get(cooldown_ms, Settings) of
                                true  -> {[AId | Acc], L#{{Id, K} => Now}};
                                false -> {Acc, L}
                            end;
                         (_, Acc) -> Acc
                      end, {[], maps:get(last_analysis, S)}, New),
    Status = #{checked_at => Now, next_at => Now + maps:get(every_ms, Settings), results => Results},
    %% opened or resolved alerts are saved now, not at the next snapshot
    S0 = case New =/= [] orelse ToResolve =/= [] of
        true -> save_soon(S);
        false -> S
    end,
    S1 = schedule(Id, maps:get(next_at, Status), S0),
    {reply, {ok, New, Analyze}, S1#{status := St#{Id => Status}, last_analysis := LA}};
handle_call({ack, AlertId, By}, _From, S) ->
    case ets:lookup(?TAB, AlertId) of
        [{_, A}] ->
            A1 = A#{acked_at => now_ms(), acked_by => By,
                    status => case maps:get(status, A) of <<"open">> -> <<"acknowledged">>; X -> X end},
            ets:insert(?TAB, {AlertId, A1}),
            publish(maps:get(instance, A1), A1#{event => acknowledged}),
            {reply, {ok, A1}, S};
        [] ->
            {reply, {error, not_found}, S}
    end;
handle_call({forget, Inst}, _From, #{status := St} = S) ->
    Now = now_ms(),
    [resolve(AId, Now) || {AId, #{instance := I, status := Status}} <- ets:tab2list(?TAB),
                          I =:= Inst, Status =/= <<"resolved">>],
    {reply, ok, unschedule(Inst, (save_soon(S))#{status := maps:remove(Inst, St)})};
handle_call({status, all}, _From, #{status := St} = S) ->
    {reply, St, S};
handle_call({status, Id}, _From, #{status := St} = S) ->
    {reply, maps:with([Id], St), S};
handle_call({raise, Inst, Key, Fields}, _From, S) ->
    case [A || #{key := K} = A <- open_of(Inst), K =:= Key] of
        [#{kind := finding} = A | _] ->
            %% the same finding again: one more occurrence, not a second alert
            A1 = occurrence(A, Fields, now_ms()),
            ets:insert(?TAB, {maps:get(id, A1), A1}),
            {reply, {ok, A1}, save_soon(S)};
        [A | _] -> {reply, {ok, A}, S};
        [] ->
            A = open_alert(Inst, Fields#{key => Key}, now_ms()),
            {reply, {ok, A}, save_soon(S)}
    end;
handle_call({verdict, AlertId, Verdict, By, Note}, _From, S) ->
    case ets:lookup(?TAB, AlertId) of
        [{_, #{instance := Inst} = A}] ->
            Now = now_ms(),
            A1 = A#{verdict => atom_to_binary(Verdict), verdict_by => By, verdict_at => Now, verdict_note => Note},
            ets:insert(?TAB, {AlertId, A1}),
            publish(Inst, A1#{event => verdict}),
            _ = case Verdict of
                true_positive -> ok;
                _ -> resolve(AlertId, Now)
            end,
            [{_, A2}] = ets:lookup(?TAB, AlertId),
            {reply, {ok, A2}, save_soon(S)};
        [] ->
            {reply, {error, not_found}, S}
    end;
handle_call({clear, Inst, Key}, _From, S) ->
    Ids = [Id || #{id := Id, key := K} <- open_of(Inst), K =:= Key],
    [resolve(Id, now_ms()) || Id <- Ids],
    {reply, ok, case Ids of [] -> S; _ -> save_soon(S) end};
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_request}, S}.

handle_cast({analysis, AlertId, Fields}, S) ->
    case ets:lookup(?TAB, AlertId) of
        [{_, A}] ->
            A1 = maps:merge(A, Fields),
            ets:insert(?TAB, {AlertId, A1}),
            %% a finished analysis is saved and announced at once
            _ = case maps:get(analysis_status, Fields, null) of
                St when St =:= <<"done">>; St =:= <<"failed">> ->
                    save(maps:get(dir, S)),
                    publish(maps:get(instance, A1), A1#{event => analysed});
                _ -> ok
            end;
        [] -> ok
    end,
    {noreply, S};
handle_cast({changed, Id}, #{next := Next, running := R} = S) ->
    case maps:is_key(Id, Next) orelse maps:is_key(Id, R) of
        true  -> {noreply, S};
        false -> {noreply, schedule(Id, now_ms() + phase(Id), S)}
    end;
handle_cast({deleted, Id}, S) ->
    {noreply, unschedule(Id, S)};
handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info(load, S) ->
    %% the instances that exist when the monitor starts; later ones arrive by changed/1
    case whereis(device_profiles) of
        undefined ->
            erlang:send_after(1_000, self(), load),
            {noreply, S};
        _ ->
            Now = now_ms(),
            Ids = [Id || #{<<"id">> := Id} <- catch_list(fun device_profiles:list_profiles/0)],
            {noreply, lists:foldl(fun(Id, Acc) -> schedule(Id, Now + phase(Id), Acc) end, S, Ids)}
    end;
handle_info(tick, #{running := R} = S) ->
    Now = now_ms(),
    Room = max(0, min(limit(monitor_max_starts_per_tick, ?MAX_STARTS_PER_TICK),
                      limit(monitor_max_running, ?MAX_RUNNING) - map_size(R))),
    {Due, S1} = take_due(Now, Room, S, []),
    S2 = lists:foldl(fun start_check/2, S1, Due),
    erlang:send_after(?TICK_MS, self(), tick),
    {noreply, S2};
handle_info({'EXIT', Pid, Reason}, #{running := R, pids := Pids} = S) ->
    case maps:take(Pid, Pids) of
        {Id, Pids1} ->
            Reason =:= normal orelse logger:warning("[eagent_monitor] check of ~s failed: ~p", [Id, Reason]),
            {noreply, S#{running := maps:remove(Id, R), pids := Pids1}};
        error ->
            {noreply, S}
    end;
handle_info(save_now, #{dir := Dir} = S) ->
    save(Dir),
    {noreply, S#{save_timer := undefined}};
handle_info(snapshot, #{dir := Dir} = S) ->
    Cut = now_ms() - ?KEEP_RESOLVED_MS,
    [ets:delete(?TAB, Id) || {Id, #{status := <<"resolved">>, resolved_at := T}} <- ets:tab2list(?TAB), T < Cut],
    save(Dir),
    erlang:send_after(?SNAPSHOT_MS, self(), snapshot),
    {noreply, S};
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, #{dir := Dir}) -> save(Dir).
code_change(_OldVsn, S, _Extra) -> {ok, S}.

%% -- The schedule ----------------------------------------------------------------

%% An instance's own point within ?SPREAD_MS, the same on every start.
phase(Id) -> erlang:phash2(Id, limit(monitor_spread_ms, ?SPREAD_MS)).

schedule(Id, At, #{sched := Sch, next := Next} = S) ->
    Sch1 = case maps:find(Id, Next) of
        {ok, Old} -> gb_sets:delete_any({Old, Id}, Sch);
        error -> Sch
    end,
    S#{sched := gb_sets:add({At, Id}, Sch1), next := Next#{Id => At}}.

unschedule(Id, #{sched := Sch, next := Next} = S) ->
    case maps:take(Id, Next) of
        {At, Next1} -> S#{sched := gb_sets:delete_any({At, Id}, Sch), next := Next1};
        error -> S
    end.

%% Up to N instances whose check is due, taken off the schedule (a check
%% puts its instance back with its next time, see the results call).
take_due(_Now, 0, S, Acc) -> {lists:reverse(Acc), S};
take_due(Now, N, #{sched := Sch, next := Next} = S, Acc) ->
    case gb_sets:is_empty(Sch) of
        true -> {lists:reverse(Acc), S};
        false ->
            case gb_sets:smallest(Sch) of
                {At, Id} when At =< Now ->
                    take_due(Now, N - 1, S#{sched := gb_sets:delete({At, Id}, Sch),
                                            next := maps:remove(Id, Next)}, [Id | Acc]);
                _ ->
                    {lists:reverse(Acc), S}
            end
    end.

start_check(Id, #{running := R, pids := Pids} = S) ->
    case maps:is_key(Id, R) of
        true -> schedule(Id, now_ms() + ?TICK_MS, S);      %% still checking: try again shortly
        false ->
            Pid = spawn_link(fun() -> scheduled_cycle(Id) end),
            S#{running := R#{Id => Pid}, pids := Pids#{Pid => Id}}
    end.

%% A due instance: its profile is read now, in the check's own process. An
%% instance not monitored (or gone) is not rescheduled; changed/1 brings it back.
scheduled_cycle(Id) ->
    case catch device_profiles:get_profile(Id) of
        {ok, P} ->
            case maps:get(enabled, settings(P)) of
                true -> _ = cycle(P), ok;
                false -> ok
            end;
        _ -> ok
    end.

%% An instance's alerts that are not resolved, without walking the others.
open_of(Inst) ->
    [A || {_, AId} <- ets:lookup(?OPEN, Inst), {_, #{status := St} = A} <- ets:lookup(?TAB, AId),
          St =/= <<"resolved">>].

%% Opened or resolved alerts reach the disk within ?SAVE_DELAY_MS, once for a
%% burst (they were saved at each one, in this process: at 20,000 instances 200
%% alerts opening at once meant 200 saves of the whole table while every check
%% result waited).
save_soon(#{save_timer := undefined} = S) ->
    S#{save_timer := erlang:send_after(?SAVE_DELAY_MS, self(), save_now)};
save_soon(S) -> S.

limit(Key, Default) ->
    case application:get_env(agents, Key) of
        {ok, V} when is_integer(V), V > 0 -> V;
        _ -> Default
    end.

%% -- The cycle (runs outside the server) --------------------------------------

cycle(#{<<"id">> := Id} = P) ->
    Settings = settings(P),
    Window = maps:get(window_ms, Settings),
    Judge = maps:get(judge, Settings),
    Metrics = [metric_state(M, catch device_metrics:summary(Id, maps:get(<<"name">>, M), #{window_ms => Window}), Judge)
               || M <- maps:get(<<"metrics">>, P, []),
                  maps:is_key(<<"min">>, M) orelse maps:is_key(<<"max">>, M)],
    Checks = [routine_check(Id, Msg) || Msg <- maps:get(checks, Settings), is_binary(Msg)],
    Results = Metrics ++ Checks,
    case catch gen_server:call(?MODULE, {results, Id, Results, Settings}, 30_000) of
        {ok, _New, []} -> ok;
        {ok, _New, Analyze} -> analyse(P, Analyze, Window);   %% one analysis for all of them
        _ -> ok
    end,
    Results.

routine_check(Id, Msg) ->
    Key = <<"check:", Msg/binary>>,
    Base = #{key => Key, kind => check, check => Msg},
    case catch eagent_chat:chat(Id, Msg, #{mode => monitor, requester => ?REQUESTER}) of
        {ok, #{path := skipped, why := Why}} ->
            Base#{state => not_learned, detail => teach(Id, Msg, Why)};
        {ok, #{path := fast, reply := Reply} = R} ->
            Base#{state => ok, detail => clip(Reply), procedure => maps:get(procedure, R, null),
                  run_id => maps:get(run_id, R, null)};
        {ok, #{path := Path, reply := Reply, escalated := Why} = R} when Why =/= null,
                                                                      Path =:= deep orelse Path =:= template ->
            %% the replay found something abnormal: the model's answer (or,
            %% without a model, the prepared explanation) is the analysis
            Base#{state => abnormal, detail => Why, analysis => Reply, analysis_source => Path,
                  run_id => maps:get(run_id, R, null)};
        {ok, #{path := deep, reply := Reply}} ->
            Base#{state => ok, detail => clip(Reply)};
        Other ->
            Base#{state => error, detail => fmt(Other)}
    end.

%% Nothing to replay for a routine check: the model is asked it (at most
%% hourly), in its own process, so the answer can become its procedure. A
%% procedure learned but not trusted yet is waited for.
teach(Id, Msg, Why) ->
    Teachable = Why =:= <<"no_procedure">> orelse binary:match(Why, <<"retired">>) =/= nomatch,
    Now = now_ms(),
    Due = case catch ets:lookup(?TEACH, {Id, Msg}) of
        [{_, At}] -> Now - At >= ?TEACH_EVERY_MS;
        [] -> true;
        _ -> false                                    %% no table: not running
    end,
    case Teachable andalso Due of
        true ->
            ets:insert(?TEACH, {{Id, Msg}, Now}),
            _ = spawn(fun() -> catch eagent_chat:chat(Id, Msg, #{requester => <<"monitor:check">>}) end),
            <<Why/binary, "; the model was asked, to learn it">>;
        false -> Why
    end.

%% New metric alerts of one check: ask the instance's model once about all
%% of them (they are usually one incident), with its dependencies' state.
analyse(#{<<"id">> := Id} = P, AlertIds, Window) ->
    Alerts = [A || AId <- AlertIds, {_, #{metric := _} = A} <- ets:lookup(?TAB, AId)],
    case Alerts of
        [] -> ok;
        _ ->
            Deps = dependencies(P),
            Running = #{analysis_status => <<"running">>, dependencies => Deps},
            [gen_server:cast(?MODULE, {analysis, AId, Running}) || #{id := AId} <- Alerts],
            Msg = <<(analysis_request(P, Alerts, Window))/binary,
                    (catch_bin(fun() -> eagent_owners:context(P) end))/binary>>,
            Fields = case catch eagent_chat:chat(Id, Msg, #{mode => deep, requester => ?REQUESTER}) of
                {ok, #{path := template} = R} ->
                    %% no model to ask (or its call failed): each abnormal metric's
                    %% prepared explanation, not the request's generic one
                    Cause = case maps:get(template, R, #{}) of
                        #{cause := model_failed} -> {model_failed, maps:get(model_error, R, null)};
                        _ -> {no_model, <<"no model">>}
                    end,
                    #{analysis => prepared_analysis(P, Alerts, Cause), analysis_status => <<"done">>,
                      analysis_source => template, run_id => maps:get(run_id, R, null)};
                {ok, #{reply := Reply} = R} ->
                    %% the model's answer, or without one the prepared explanation (template)
                    #{analysis => Reply, analysis_status => <<"done">>,
                      analysis_source => maps:get(path, R, deep), run_id => maps:get(run_id, R, null)};
                Other ->
                    logger:warning("[eagent_monitor] analysis of ~s failed: ~0p", [Id, Other]),
                    #{analysis_status => <<"failed">>}
            end,
            [gen_server:cast(?MODULE, {analysis, AId, Fields}) || #{id := AId} <- Alerts],
            ok
    end.

%% Without a model: the prepared explanation of each abnormal metric
%% (eagent_explain, its abnormal:<metric> template first).
prepared_analysis(P, Alerts, Cause) ->
    Texts = [maps:get(reply, eagent_explain:explain(P, <<"monitoring: ", M/binary>>,
                                                    {escalated, {abnormal, #{metric => M, value => V}}, undefined},
                                                    #{cause => Cause}))
             || #{metric := M, value := V} <- Alerts],
    iolist_to_binary(lists:join(<<"\n\n">>, Texts)).

analysis_request(P, Alerts, Window) ->
    Lines = [alert_line(A, Window) || A <- Alerts],
    iolist_to_binary([<<"Monitoring alert for ">>, maps:get(<<"name">>, P), <<":">>, Lines,
                      <<"\nFind out what is going on, using the documentation and the metrics, and say "
                        "what should be done. Do not change anything on the target.">>]).

alert_line(#{metric := M, value := V} = A, Window) ->
    Unit = case maps:get(unit, A, null) of null -> <<>>; U -> <<" ", U/binary>> end,
    Range = case {maps:get(min, A, null), maps:get(max, A, null)} of
        {null, Hi} -> [<<"at most ">>, num(Hi)];
        {Lo, null} -> [<<"at least ">>, num(Lo)];
        {Lo, Hi}   -> [num(Lo), <<" to ">>, num(Hi)]
    end,
    Stats = case maps:get(window, A, #{}) of
        #{min := Mn, mean := Me, max := Mx, count := N} ->
            [<<" Over the last ">>, integer_to_binary(Window div 60_000), <<" minutes: min ">>, num(Mn),
             <<", mean ">>, num(Me), <<", max ">>, num(Mx), <<" (">>, integer_to_binary(N), <<" samples).">>];
        _ -> []
    end,
    [<<"\n- ">>, M, <<" is ">>, num(V), Unit, <<", outside its normal range (">>, Range, Unit, <<").">>, Stats].

%% An alert of another part of eagent (eagent_golden: answers that got
%% worse), kept until clear/2: one open alert per instance and Key. Fields
%% as for open_alert/3 (kind, detail, ...).
-spec raise(binary(), binary(), map()) -> {ok, map()} | {error, term()}.
raise(Inst, Key, Fields) ->
    case catch gen_server:call(?MODULE, {raise, Inst, Key, Fields}) of
        {ok, A} -> {ok, A};
        Other -> {error, Other}
    end.

%% A person's verdict on an alert (a finding, mostly): true_positive keeps it
%% open (the attack was real; the alert stays until it is dealt with),
%% false_positive or benign resolves it. By: who; Note: why (or null).
-spec verdict(binary(), true_positive | false_positive | benign, binary() | null, binary() | null) ->
    {ok, map()} | {error, not_found | term()}.
verdict(AlertId, Verdict, By, Note) when Verdict =:= true_positive; Verdict =:= false_positive;
                                         Verdict =:= benign ->
    case catch gen_server:call(?MODULE, {verdict, AlertId, Verdict, By, Note}) of
        {ok, A} -> {ok, A};
        {error, _} = E -> E;
        Other -> {error, Other}
    end.

-spec clear(binary(), binary()) -> ok.
clear(Inst, Key) ->
    _ = catch gen_server:call(?MODULE, {clear, Inst, Key}),
    ok.

%% -- Internal -----------------------------------------------------------------

open_alert(Inst, R, Now) ->
    Id = <<"alert_", (binary:encode_hex(crypto:strong_rand_bytes(6), lowercase))/binary>>,
    A0 = (maps:with([key, kind, metric, check, unit, min, max, value, window, detail, analysis, run_id,
                     analysis_source,
                     %% a finding's: what it is, how bad, how sure, what shows it, and
                     %% the domain's own fields (data, kept as given)
                     title, description, severity_id, confidence, evidence, data], R))#{
        id => Id, instance => Inst, status => <<"open">>, opened_at => Now,
        analysis_status => case maps:is_key(analysis, R) of true -> <<"done">>; false -> null end},
    A = case maps:get(kind, A0, undefined) of
        finding -> A0#{occurrences => 1, last_seen => Now};
        _ -> A0
    end,
    ets:insert(?TAB, {Id, A}),
    ets:insert(?OPEN, {Inst, Id}),
    logger:notice("[eagent_monitor] alert ~s opened for ~s: ~s", [Id, Inst, maps:get(key, A)]),
    publish(Inst, A#{event => opened}),
    A.

%% A finding seen again: count, last seen, newest evidence first (at most
%% 20), the higher severity.
occurrence(A, Fields, Now) ->
    Ev = lists:sublist(maps:get(evidence, Fields, []) ++ maps:get(evidence, A, []), 20),
    A#{occurrences => maps:get(occurrences, A, 1) + 1, last_seen => Now, evidence => Ev,
       severity_id => max(maps:get(severity_id, A, 0), maps:get(severity_id, Fields, 0))}.

resolve(AId, Now) ->
    case ets:lookup(?TAB, AId) of
        [{_, #{instance := Inst} = A}] ->
            A1 = A#{status => <<"resolved">>, resolved_at => Now},
            ets:insert(?TAB, {AId, A1}),
            ets:delete_object(?OPEN, {Inst, AId}),
            logger:notice("[eagent_monitor] alert ~s resolved for ~s", [AId, Inst]),
            publish(Inst, A1#{event => resolved});
        [] -> ok
    end.

%% On MQTT when the bridge runs (eagent/alerts/<instance>, QoS 1).
publish(Inst, #{event := Ev} = Alert) ->
    eagent_events:emit(<<"alert.", (atom_to_binary(Ev))/binary>>, Inst, maps:remove(event, Alert)),
    case whereis(mqtt_client) of
        undefined -> ok;
        _ -> catch mqtt_client:publish(<<"eagent/alerts/", Inst/binary>>, jsx:encode(Alert), 1)
    end,
    ok.

save(undefined) -> ok;
save(Dir) ->
    case ets_snapshot:save([?TAB], Dir) of
        ok -> ok;
        Err -> logger:warning("[eagent_monitor] snapshot to ~s failed: ~p", [Dir, Err])
    end.

catch_list(F) -> try F() of L when is_list(L) -> L; _ -> [] catch _:_ -> [] end.
catch_bin(F) -> try F() of B when is_binary(B) -> B; _ -> <<>> catch _:_ -> <<>> end.

%% The instances P depends on, with their health when the alert opened.
dependencies(P) ->
    [#{id => D, state => maps:get(state, H), abnormal => maps:get(abnormal, H)}
     || D <- maps:get(<<"depends_on">>, P, []),
        H <- [try eagent_owners:health(D) catch _:_ -> #{state => unknown, abnormal => []} end]].

null_if(undefined) -> null;
null_if(V) -> V.

num(N) when is_integer(N) -> integer_to_binary(N);
num(N) when is_float(N) -> float_to_binary(N, [{decimals, 3}, compact]);
num(Other) -> iolist_to_binary(io_lib:format("~p", [Other])).

clip(null) -> null;
clip(B) when is_binary(B) ->
    case string:length(B) =< 300 of
        true -> B;
        false -> <<(unicode:characters_to_binary(string:slice(B, 0, 300)))/binary, "…"/utf8>>
    end.

fmt(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

now_ms() -> erlang:system_time(millisecond).
