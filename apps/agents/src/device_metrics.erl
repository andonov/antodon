%% device_metrics.erl
%% In-memory time series of numeric metrics per device / software component,
%% so agents can look at what a target has been doing, not just its docs.
%%
%% Ingest: MQTT devices/<device>/metrics (mqtt_topic_router), HTTP
%% POST /api/devices/<device>/metrics (device_metrics_handler), or
%% record/3 directly. Payload (JSON), either form:
%%   {"ts": 1792104000000, "metrics": {"pressure_bar": 5.2, "temp_c": 41}}
%%   {"pressure_bar": 5.2, "temp_c": 41}               (ts = now)
%% ts: epoch milliseconds, epoch seconds, or an RFC 3339 string.
%%
%% Bounded memory (agents app env, defaults in brackets):
%%   metrics_max_series            [10000]   new series beyond this refused (counted, warned at most once a
%%                                           minute, series_status/0): size it as owners x their metrics
%%   metrics_max_samples           [10000]   per series; oldest dropped
%%   metrics_retention_ms     [604800000]    7 days; older samples dropped
%%   metrics_store                 [file]    file: snapshots as files even when eagent's
%%                                           store (Mnesia) runs; db: in the store
%%
%% Intake without a process: record/3 writes the sample and its series straight
%% into the tables (public, write_concurrency), in the caller's own process.
%% With many devices each pushing every few seconds, one process taking every
%% reading became the bottleneck: at 10,000 devices its mailbox reached ~10,000
%% messages and readings reached the monitor too late (satellite-swarm-eagents,
%% 2026-12-05). A series is written by its own device's pushes, so writers do not
%% contend; the process keeps the snapshot, the retention sweep and deletions.
%%
%% Persistence: the tables are snapshotted to AGENTS_METRICS_DIR (else the
%% agents `metrics_dir` setting, default /data/metrics) every
%% metrics_snapshot_ms [60000] when changed, and at shutdown; reloaded at
%% start. A crash loses at most one interval. If the directory is not
%% writable the data stays in memory only (logged).
-module(device_metrics).
-behaviour(gen_server).

-export([known_device/1, series_status/0]).
-export([start_link/0,
         record/3, ingest_json/2, parse_payload/1,
         list_devices/0, list_metrics/1, recent/3, summary/3,
         valid_name/1, snapshot/0, metrics_dir/0, delete_device/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(SAMPLES, device_metrics_samples).   %% ordered_set {{Dev, Metric, Ts, Seq}, Value}
-define(SERIES,  device_metrics_series).    %% set {{Dev, Metric}, Count, LastTs, LastValue}
-define(SWEEP_MS, 60_000).

%% -- API --------------------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% All of a device's samples and series (its instance was deleted).
-spec delete_device(binary()) -> {ok, non_neg_integer()}.
delete_device(Dev) ->
    gen_server:call(?MODULE, {delete_device, Dev}).

%% Metrics :: #{Name => number()}; Ts :: epoch ms | undefined (now).
-spec record(binary(), map(), integer() | undefined) ->
    {ok, #{stored := non_neg_integer(), rejected := [map()]}} | {error, term()}.
record(Device, Metrics, Ts) when is_map(Metrics) ->
    case {valid_name(Device), ets:whereis(?SAMPLES)} of
        {false, _} -> {error, invalid_device_id};
        {true, undefined} -> exit({noproc, {?MODULE, record, [Device]}});
        {true, _} ->
            T = ts(Ts),
            {Stored, Rejected} =
                maps:fold(fun(Name, Value, {S, R}) ->
                    case store(Device, Name, Value, T, erlang:unique_integer([positive, monotonic])) of
                        ok              -> {S + 1, R};
                        {error, Reason} -> {S, [#{metric => Name, reason => Reason} | R]}
                    end
                end, {0, []}, Metrics),
            Stored > 0 andalso changed(),
            {ok, #{stored => Stored, rejected => lists:reverse(Rejected)}}
    end.

%% Something was recorded since the last snapshot (read by the snapshot timer).
changed() -> atomics:put(persistent_term:get({?MODULE, changed}), 1, 1).
take_changed() ->
    case persistent_term:get({?MODULE, changed}, undefined) of
        undefined -> false;
        A -> atomics:exchange(A, 1, 0) =:= 1
    end.

-spec ingest_json(binary(), binary()) -> {ok, map()} | {error, term()}.
ingest_json(Device, Json) ->
    case parse_payload(Json) of
        {ok, Ts, Metrics} -> record(Device, Metrics, Ts);
        {error, _} = Err  -> Err
    end.

-spec parse_payload(binary()) -> {ok, integer() | undefined, map()} | {error, term()}.
parse_payload(Json) ->
    try jsx:decode(Json, [return_maps]) of
        #{<<"metrics">> := M} = P when is_map(M) ->
            with_ts(P, M);
        P when is_map(P) ->
            with_ts(P, maps:without([<<"ts">>, <<"timestamp">>], P));
        _ ->
            {error, payload_not_an_object}
    catch _:_ ->
        {error, invalid_json}
    end.

%% [#{device, metrics, samples, last_seen}] sorted by device. One pass over the
%% series (it was one per device: 10,000 devices x 40,000 series per call).
list_devices() ->
    ByDev = ets:foldl(fun({{D, _}, C, T, _}, Acc) ->
                          maps:update_with(D, fun({N, Cs, L}) -> {N + 1, Cs + C, max(L, T)} end, {1, C, T}, Acc)
                      end, #{}, ?SERIES),
    [#{device => D, metrics => N, samples => Cs, last_seen => L} || {D, {N, Cs, L}} <- lists:sort(maps:to_list(ByDev))].

%% [#{metric, samples, last_ts, last_value}] for one device ([] if unknown),
%% sorted by metric. It walks the device's own keys of the samples table (an
%% ordered set keyed {Device, Metric, Ts, Seq}): one step per metric, whatever
%% the number of devices.
list_metrics(Device) ->
    [#{metric => M, samples => C, last_ts => T, last_value => V}
     || M <- metric_names(Device), {_, C, T, V} <- ets:lookup(?SERIES, {Device, M})].

%% Has the device any samples? One step of the ordered set.
known_device(Device) -> metric_names(Device, ets:next(?SAMPLES, {Device, -1, 0, 0}), 1) =/= [].

metric_names(Device) -> metric_names(Device, ets:next(?SAMPLES, {Device, -1, 0, 0}), infinity).

%% Numbers sort before binaries and lists after integers, so {D, -1, 0, 0} is
%% before every key of D, and {D, M, [], 0} after every key of D's metric M.
metric_names(_, _, 0) -> [];
metric_names(Device, {Device, M, _, _}, N) ->
    [M | metric_names(Device, ets:next(?SAMPLES, {Device, M, [], 0}), dec(N))];
metric_names(_, _, _) -> [].

dec(infinity) -> infinity;
dec(N) -> N - 1.

%% Samples [{Ts, Value}] oldest first; Opts: since (ms), limit (newest N).
recent(Device, Metric, Opts) ->
    Since = maps:get(since, Opts, 0),
    Limit = maps:get(limit, Opts, 100),
    All = ets:select(?SAMPLES, [{{{Device, Metric, '$1', '_'}, '$2'},
                                 [{'>=', '$1', Since}], [{{'$1', '$2'}}]}]),
    lists:nthtail(max(0, length(All) - Limit), All).

%% Statistics over the last window_ms (default 1 h), or {error, no_data}.
summary(Device, Metric, Opts) ->
    Window = maps:get(window_ms, Opts, 3_600_000),
    Samples = recent(Device, Metric, #{since => now_ms() - Window, limit => 1_000_000}),
    case Samples of
        [] -> {error, no_data};
        _  -> {ok, stats(Samples, Window)}
    end.

%% Write the snapshot now (also done periodically and at shutdown).
snapshot() -> gen_server:call(?MODULE, snapshot, 60_000).

metrics_dir() ->
    case os:getenv("AGENTS_METRICS_DIR") of
        D when is_list(D), D =/= "" -> D;
        _ -> application:get_env(agents, metrics_dir, undefined)   %% none: in memory
    end.

%% Device ids and metric names: 1-128 of A-Z a-z 0-9 _ . : -
valid_name(N) when is_binary(N) ->
    re:run(N, <<"^[A-Za-z0-9_.:-]{1,128}$">>) =/= nomatch;
valid_name(_) ->
    false.

%% -- gen_server ---------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),          %% so terminate/2 writes the snapshot
    Dir = case ets_snapshot:usable_dir(metrics_dir()) of
        undefined ->
            logger:warning("[device_metrics] ~s not writable: metrics kept in memory only",
                           [metrics_dir()]),
            undefined;
        D -> D
    end,
    _ = persistent_term:get({?MODULE, changed}, undefined) =:= undefined andalso
        persistent_term:put({?MODULE, changed}, atomics:new(1, [])),
    Store = store(Dir),
    %% public: readings are written by the callers of record/3 (see the top)
    L1 = loaded(ets_snapshot:restore(?SAMPLES, Dir, fun() ->
        ets:new(?SAMPLES, [named_table, ordered_set, public, {read_concurrency, true}, {write_concurrency, true}]) end, Store)),
    L2 = loaded(ets_snapshot:restore(?SERIES, Dir, fun() ->
        ets:new(?SERIES, [named_table, set, public, {read_concurrency, true}, {write_concurrency, true}]) end, Store)),
    case {L1, L2} of
        {loaded, loaded} ->
            logger:info("[device_metrics] restored ~p samples in ~p series from ~s",
                        [ets:info(?SAMPLES, size), ets:info(?SERIES, size), Dir]);
        {created, created} -> ok;
        _ ->
            %% one table loaded, the other not: they would disagree; start clean
            logger:warning("[device_metrics] incomplete snapshot in ~s; starting empty", [Dir]),
            ets:delete_all_objects(?SAMPLES), ets:delete_all_objects(?SERIES)
    end,
    self() ! sweep,                          %% apply retention to restored data
    erlang:send_after(snapshot_ms(), self(), snapshot),
    {ok, #{dir => Dir, store => Store, dirty => false, saving => undefined}}.

%% Where the readings are kept: files in Dir (metrics_store = file, the default),
%% even when eagent's store runs: Mnesia's disc_copies would hold every reading in
%% memory a second time, and each sync copies and hashes the whole table (at
%% 10,000 devices it ran out of memory). metrics_store = db keeps them in the
%% store. Without a usable Dir, the store (if it runs) is used as before.
store(undefined) -> #{};
store(_Dir) ->
    case application:get_env(agents, metrics_store, file) of
        db -> #{};
        _ -> #{store => file}
    end.

%% moved from one place to the other is restored as well (a table that reported
%% `migrated` was taken for an incomplete snapshot, and both were emptied)
loaded(migrated) -> loaded;
loaded(X) -> X.

handle_call({delete_device, Dev}, _From, State) ->
    N = ets:select_delete(?SAMPLES, [{{{Dev, '_', '_', '_'}, '_'}, [], [true]}]),
    _ = ets:select_delete(?SERIES, [{{{Dev, '_'}, '_', '_', '_'}, [], [true]}]),
    {reply, {ok, N}, State#{dirty := true}};
handle_call(snapshot, _From, State) ->
    {reply, write_snapshot(State), State#{dirty := false}};
handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) -> {noreply, State}.

handle_info(sweep, State) ->
    Before = ets:info(?SAMPLES, size),
    Cutoff = now_ms() - retention_ms(),
    [trim(Key, Cutoff, max_samples()) || {Key, _, _, _} <- ets:tab2list(?SERIES)],
    erlang:send_after(?SWEEP_MS, self(), sweep),
    {noreply, State#{dirty := maps:get(dirty, State) orelse ets:info(?SAMPLES, size) =/= Before}};
%% The periodic snapshot is written by a process of its own, so readings keep
%% being recorded meanwhile: saving 1.2 million samples to the store takes
%% about 4 s (seen in production, 2026-11-28), and every push waiting behind
%% it timed out after 5 s. One at a time; what changes meanwhile is dirty
%% again and goes with the next one.
handle_info(snapshot, #{saving := undefined} = State) ->
    case maps:get(dirty, State) orelse take_changed() of
        true ->
            erlang:send_after(snapshot_ms(), self(), snapshot),
            {_, Ref} = spawn_monitor(fun() -> ok = write_snapshot(State) end),
            {noreply, State#{dirty := false, saving := Ref}};
        false ->
            erlang:send_after(snapshot_ms(), self(), snapshot),
            {noreply, State}
    end;
handle_info(snapshot, State) ->
    erlang:send_after(snapshot_ms(), self(), snapshot),
    {noreply, State};
handle_info({'DOWN', Ref, process, _, Why}, #{saving := Ref} = State) ->
    %% a snapshot that failed: its changes go with the next one
    {noreply, State#{saving := undefined, dirty := maps:get(dirty, State) orelse Why =/= normal}};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, State) ->
    _ = write_snapshot(State),
    ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% -- Internal -------------------------------------------------------------------

store(Dev, Name, Value, Ts, Seq) ->
    Key = {Dev, Name},
    IsNew = not ets:member(?SERIES, Key),
    if
        not is_number(Value) -> {error, not_a_number};
        true ->
            case valid_name(Name) of
                false -> {error, invalid_metric_name};
                true when IsNew ->
                    case ets:info(?SERIES, size) >= max_series() of
                        true  -> refused_series(), {error, too_many_series};
                        false -> insert(Key, Value, Ts, Seq)
                    end;
                true -> insert(Key, Value, Ts, Seq)
            end
    end.

%% A new series refused at the cap (metrics_max_series): counted, in the log at most once a
%% minute, and in Prometheus; a node's owners times their metrics must fit under the cap.
refused_series() ->
    C = refusals(),
    counters:add(C, 1, 1),
    Now = erlang:monotonic_time(millisecond),
    Last = counters:get(C, 2),
    _ = catch eagent_metrics:inc(eagent_metric_series_refused_total, []),
    case Last =:= 0 orelse Now - Last >= 60_000 of
        true ->
            counters:put(C, 2, Now),
            logger:warning("[device_metrics] new series refused: ~b series held, the cap metrics_max_series is ~b "
                           "(~b refused so far); raise it to the node's owners times their metrics",
                           [ets:info(?SERIES, size), max_series(), counters:get(C, 1)]);
        false -> ok
    end.

refusals() ->
    case persistent_term:get({?MODULE, refusals}, undefined) of
        undefined -> C = counters:new(2, []), persistent_term:put({?MODULE, refusals}, C), C;
        C -> C
    end.

%% The series held, the cap, and how many new series it has refused: for the dashboard.
series_status() ->
    #{series => case ets:info(?SERIES, size) of undefined -> 0; N -> N end,
      max_series => max_series(), refused => counters:get(refusals(), 1)}.

insert({Dev, Name} = Key, Value, Ts, Seq) ->
    ets:insert(?SAMPLES, {{Dev, Name, Ts, Seq}, Value}),
    case ets:insert_new(?SERIES, {Key, 1, Ts, Value}) of
        true -> ok;
        false ->
            _ = ets:update_counter(?SERIES, Key, {2, 1}),
            case ets:lookup(?SERIES, Key) of
                [{_, _, LastTs, _}] when Ts >= LastTs -> ets:update_element(?SERIES, Key, [{3, Ts}, {4, Value}]);
                _ -> true                    %% late sample: keep the newest as "last"
            end
    end,
    trim(Key, now_ms() - retention_ms(), max_samples()),
    ok.

%% Drop samples older than Cutoff, then the oldest beyond Max. Uses the
%% series' stored count and only touches the oldest keys (ordered_set), so
%% it is cheap enough to run on every insert.
trim({Dev, Name} = Key, Cutoff, Max) ->
    case ets:lookup(?SERIES, Key) of
        [{_, Count, _, _}] ->
            N1 = drop_oldest(Dev, Name, Count, fun({_, _, Ts, _}, _N) -> Ts < Cutoff end),
            N2 = drop_oldest(Dev, Name, N1, fun(_, N) -> N > Max end),
            case N2 of
                0 -> ets:delete(?SERIES, Key);
                _ -> ets:update_element(?SERIES, Key, {2, N2})
            end;
        [] ->
            ok
    end.

%% Delete oldest samples while Pred(Key, CountLeft) holds; returns count left.
drop_oldest(_Dev, _Name, 0, _Pred) -> 0;
drop_oldest(Dev, Name, N, Pred) ->
    case ets:next(?SAMPLES, {Dev, Name, -1 bsl 62, 0}) of
        {Dev, Name, _, _} = K ->
            case Pred(K, N) of
                true  -> ets:delete(?SAMPLES, K), drop_oldest(Dev, Name, N - 1, Pred);
                false -> N
            end;
        _ -> 0
    end.

stats(Samples, WindowMs) ->
    Values = [V || {_, V} <- Samples],
    N = length(Values),
    Mean = lists:sum(Values) / N,
    Var = lists:sum([(V - Mean) * (V - Mean) || V <- Values]) / N,
    {FirstTs, FirstV} = hd(Samples),
    {LastTs, LastV} = lists:last(Samples),
    #{count => N, min => lists:min(Values), max => lists:max(Values),
      mean => round4(Mean), stddev => round4(math:sqrt(Var)),
      first => FirstV, first_ts => FirstTs, last => LastV, last_ts => LastTs,
      window_ms => WindowMs, slope_per_min => slope_per_min(Samples)}.

%% Least-squares slope in value units per minute (0.0 for < 2 distinct times).
slope_per_min(Samples) ->
    N = length(Samples),
    Xs = [T / 60000 || {T, _} <- Samples],
    Ys = [V || {_, V} <- Samples],
    Mx = lists:sum(Xs) / N, My = lists:sum(Ys) / N,
    Sxx = lists:sum([(X - Mx) * (X - Mx) || X <- Xs]),
    case Sxx == 0 of
        true  -> 0.0;
        false -> round4(lists:sum([(X - Mx) * (Y - My) || {X, Y} <- lists:zip(Xs, Ys)]) / Sxx)
    end.

with_ts(P, Metrics) ->
    case maps:get(<<"ts">>, P, maps:get(<<"timestamp">>, P, undefined)) of
        undefined -> {ok, undefined, Metrics};
        T when is_integer(T), T < 100_000_000_000 -> {ok, T * 1000, Metrics};   %% seconds
        T when is_integer(T) -> {ok, T, Metrics};
        T when is_float(T) -> {ok, round(T * 1000), Metrics};                     %% float seconds
        T when is_binary(T) ->
            try {ok, calendar:rfc3339_to_system_time(binary_to_list(T), [{unit, millisecond}]), Metrics}
            catch _:_ -> {error, invalid_timestamp}
            end;
        _ -> {error, invalid_timestamp}
    end.

write_snapshot(#{dir := Dir} = State) ->
    case ets_snapshot:save([?SAMPLES, ?SERIES], Dir, maps:get(store, State, #{})) of
        ok -> ok;
        {error, R} = E ->
            logger:warning("[device_metrics] snapshot to ~s failed: ~p", [Dir, R]),
            E
    end.

snapshot_ms() -> application:get_env(agents, metrics_snapshot_ms, 60_000).

ts(undefined) -> now_ms();
ts(T) when is_integer(T) -> T.

now_ms() -> erlang:system_time(millisecond).

round4(X) -> round(X * 10000) / 10000.

max_series()   -> application:get_env(agents, metrics_max_series, 10_000).
max_samples()  -> application:get_env(agents, metrics_max_samples, 10_000).
retention_ms() -> application:get_env(agents, metrics_retention_ms, 7 * 24 * 3_600_000).
