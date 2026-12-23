%% ese_metrics.erl
%% What the running swarm measures about itself (specification §17.2, §18,
%% OBS-001, OBS-002, OBS-004).
%%
%% Two parts, both cheap enough to leave on:
%%   - counters on the hot paths: incr/1 counts a message of a class,
%%     observe/2 puts a handling time into a log2 histogram (bucket k holds
%%     2^(k-1)..2^k-1 microseconds). Both are one atomic add in a `counters`
%%     array; when the metrics are not running they do nothing.
%%   - a sampler: every `metrics_interval_ms` (default 1000) a snapshot of
%%       node      memory, processes, run queues, scheduler utilization,
%%                 reductions per second
%%       rates     messages per second of each class since the last snapshot
%%       latency   p50/p95/p99/max of each histogram (cumulative)
%%       classes   for a bounded sample of processes of each class (owners,
%%                 cluster/plane/shell managers, steppers, validator shards,
%%                 model gate, clock): memory, mailbox length, reductions,
%%                 as p50/p95/p99/max, and the class's largest mailbox seen
%%       run       the clock's simulation time and epoch, wall time
%%     kept in memory (the last ?KEEP) and, with the app env metrics_log set,
%%     appended to that file as one JSON line each (§18.2).
%% Sampling, not walking every process, keeps the measuring from becoming
%% the workload (OBS-002): at most `metrics_sample` processes per class.
-module(ese_metrics).
-behaviour(gen_server).

-export([start_link/0, incr/1, observe/2, snapshot/0, last/1, classes/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(KEY, {?MODULE, counters}).
-define(KEEP, 600).
-define(BUCKETS, 26).
-define(MSG, [telemetry, advance, command, summary, goal, procedure]).
-define(HIST, [advance_us, command_us]).

classes() -> #{messages => ?MSG, histograms => ?HIST}.

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

incr(Class) ->
    case persistent_term:get(?KEY, undefined) of
        undefined -> ok;
        {C, _} -> counters:add(C, index(Class, ?MSG), 1)
    end.

observe(Hist, Us) ->
    case persistent_term:get(?KEY, undefined) of
        undefined -> ok;
        {_, H} -> counters:add(H, (index(Hist, ?HIST) - 1) * ?BUCKETS + bucket(Us), 1)
    end.

snapshot() -> gen_server:call(?MODULE, snapshot, 60_000).

last(N) -> gen_server:call(?MODULE, {last, N}).

%% -- gen_server ---------------------------------------------------------------

init([]) ->
    C = counters:new(length(?MSG), [write_concurrency]),
    H = counters:new(length(?HIST) * ?BUCKETS, [write_concurrency]),
    persistent_term:put(?KEY, {C, H}),
    erlang:system_flag(scheduler_wall_time, true),
    File = case application:get_env(ese, metrics_log) of
        {ok, F} -> ok = filelib:ensure_dir(F), F;
        undefined -> undefined
    end,
    Interval = application:get_env(ese, metrics_interval_ms, 1000),
    erlang:send_after(Interval, self(), sample),
    {ok, #{interval => Interval, file => File, kept => [], prev => base()}}.

handle_call(snapshot, _From, S) ->
    {Snap, S1} = take(S),
    {reply, Snap, S1};
handle_call({last, N}, _From, #{kept := K} = S) ->
    {reply, lists:sublist(K, N), S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info(sample, #{interval := I} = S) ->
    {_, S1} = take(S),
    erlang:send_after(I, self(), sample),
    {noreply, S1};
handle_info(_Info, S) ->
    {noreply, S}.

%% -- snapshots ------------------------------------------------------------------

base() ->
    {C, _} = persistent_term:get(?KEY),
    #{wall_us => erlang:monotonic_time(microsecond),
      sched => lists:sort(erlang:statistics(scheduler_wall_time)),
      reductions => element(1, erlang:statistics(reductions)),
      msgs => [counters:get(C, I) || I <- lists:seq(1, length(?MSG))]}.

take(#{prev := Prev, kept := Kept, file := File} = S) ->
    Now = base(),
    Dt = max(1, maps:get(wall_us, Now) - maps:get(wall_us, Prev)) / 1.0e6,
    Util = [(A1 - A0) / max(1, T1 - T0)
            || {{I, A0, T0}, {I, A1, T1}} <- lists:zip(maps:get(sched, Prev), maps:get(sched, Now))],
    Mem = maps:from_list(erlang:memory()),
    Clock = try ese_clock:now() catch _:_ -> #{} end,
    Snap = #{wall_ms => erlang:system_time(millisecond),
             run => #{sim_ns => maps:get(sim_ns, Clock, null), clock_epoch => maps:get(clock_epoch, Clock, null),
                      satellites => ese:count()},
             node => #{memory_total => maps:get(total, Mem), memory_processes => maps:get(processes, Mem),
                       memory_ets => maps:get(ets, Mem), memory_binary => maps:get(binary, Mem),
                       process_count => erlang:system_info(process_count),
                       run_queue => erlang:statistics(total_run_queue_lengths_all),
                       scheduler_utilization => #{avg => avg(Util), max => lists:max([0.0 | Util])},
                       reductions_per_s => (maps:get(reductions, Now) - maps:get(reductions, Prev)) / Dt},
             rates => maps:from_list([{K, (N1 - N0) / Dt}
                                      || {K, N0, N1} <- lists:zip3(?MSG, maps:get(msgs, Prev), maps:get(msgs, Now))]),
             latency_us => maps:from_list([{H, hist(H)} || H <- ?HIST]),
             classes => classes_now()},
    _ = case File of
        undefined -> ok;
        _ -> file:write_file(File, [json:encode(jsonable(Snap)), $\n], [append])
    end,
    {Snap, S#{prev := Now, kept := lists:sublist([Snap | Kept], ?KEEP)}}.

%% -- process classes, sampled ------------------------------------------------------

classes_now() ->
    K = application:get_env(ese, metrics_sample, 1000),
    %% managers by level, from their ids: c- cluster, p- plane, s- shell
    Mgrs = case ets:select(ese_managers, [{{'$1', '$2'}, [], [{{'$1', '$2'}}]}], K * 4) of
        {Ms, _} -> Ms;
        '$end_of_table' -> []
    end,
    ByLevel = maps:groups_from_list(fun({<<"c-", _/binary>>, _}) -> cluster_managers;
                                       ({<<"p-", _/binary>>, _}) -> plane_managers;
                                       ({<<"s-", _/binary>>, _}) -> shell_managers;
                                       (_) -> orchestrator
                                    end, fun({_, P}) -> P end, Mgrs),
    Owners = case ets:select(ese_owners, [{{'_', '$1'}, [], ['$1']}], K) of
        {Os, _} -> Os;
        '$end_of_table' -> []
    end,
    Parts = lists:seq(0, ese:partitions() - 1),
    Named = fun(F) -> [P || N <- Parts, P <- [whereis(F(N))], is_pid(P)] end,
    maps:from_list([{Class, stats(Pids)} || {Class, Pids} <- [
        {owners, Owners},
        {cluster_managers, lists:sublist(maps:get(cluster_managers, ByLevel, []), K)},
        {plane_managers, maps:get(plane_managers, ByLevel, [])},
        {shell_managers, maps:get(shell_managers, ByLevel, [])},
        {orchestrator, maps:get(orchestrator, ByLevel, [])},
        {steppers, Named(fun ese_stepper:name/1)},
        {safety_shards, Named(fun ese_safety_shard:name/1)},
        {model_gate, [P || P <- [whereis(ese_model)], is_pid(P)]},
        {clock, [P || P <- [whereis(ese_clock)], is_pid(P)]}]]).

stats([]) -> #{count => 0};
stats(Pids) ->
    Info = [I || P <- Pids, I <- [erlang:process_info(P, [memory, message_queue_len, reductions])], I =/= undefined],
    Col = fun(K) -> lists:sort([proplists:get_value(K, I) || I <- Info]) end,
    #{count => length(Info), memory_bytes => pcts(Col(memory)), mailbox => pcts(Col(message_queue_len)),
      reductions => pcts(Col(reductions))}.

%% -- histograms ---------------------------------------------------------------------

bucket(Us) when Us < 1 -> 1;
bucket(Us) -> min(?BUCKETS, 1 + bit_length(trunc(Us))).

bit_length(0) -> 0;
bit_length(N) -> 1 + bit_length(N bsr 1).

hist(H) ->
    {_, C} = persistent_term:get(?KEY),
    Base = (index(H, ?HIST) - 1) * ?BUCKETS,
    Counts = [counters:get(C, Base + B) || B <- lists:seq(1, ?BUCKETS)],
    Total = lists:sum(Counts),
    Upper = fun(B) -> (1 bsl (B - 1)) end,          %% bucket B ends below 2^(B-1) us
    Q = fun(P) -> quantile(Counts, Total * P, 1, 0, Upper) end,
    case Total of
        0 -> #{count => 0};
        _ -> #{count => Total, p50 => Q(0.50), p95 => Q(0.95), p99 => Q(0.99),
               max => Upper(lists:max([B || {B, N} <- lists:enumerate(Counts), N > 0]))}
    end.

quantile([N | Rest], Target, B, Acc, Upper) ->
    case Acc + N >= Target of
        true -> Upper(B);
        false -> quantile(Rest, Target, B + 1, Acc + N, Upper)
    end;
quantile([], _, B, _, Upper) -> Upper(B).

%% -- helpers -------------------------------------------------------------------------

index(X, L) -> index(X, L, 1).
index(X, [X | _], I) -> I;
index(X, [_ | T], I) -> index(X, T, I + 1).

avg([]) -> 0.0;
avg(L) -> lists:sum(L) / length(L).

pcts([]) -> #{};
pcts(L) -> #{p50 => pct(L, 50), p95 => pct(L, 95), p99 => pct(L, 99), max => lists:last(L)}.
pct(L, P) -> lists:nth(max(1, min(length(L), round(length(L) * P / 100))), L).

jsonable(M) when is_map(M) -> maps:from_list([{K, jsonable(V)} || {K, V} <- maps:to_list(M)]);
jsonable(L) when is_list(L) -> [jsonable(X) || X <- L];
jsonable(X) -> X.
