%% eagent_stats.erl
%% What the eagent instances did and how well: one row per pipeline run
%% (eagent_pipeline), kept 30 days in ETS and snapshotted to
%% AGENTS_STATS_DIR (else the agents `stats_dir` setting, default
%% /data/stats); summary/1 turns them into the dashboard's figures
%% (GET /api/eagents/stats, page /eagents).
%%
%% A row: ts, instance, kind, path (fast: answered from a learned procedure,
%% no model | deep: the local model | template: a prepared explanation, the
%% model could not be asked), escalated (a fast attempt gave way) and why, duration_ms (request to answer), model_ms
%% (the model's part), procedure, learned (deep: learned | merged | skipped),
%% run_id (agentlearn trace), error, outcome (filled in once agentlearn or a
%% person scores the run). The last 300 runs also keep their phase trace and
%% a shortened request and reply (recent_runs/1, the dashboard's "inside a
%% request" view).
-module(eagent_stats).
-behaviour(gen_server).

-export([start_link/0, record/1, summary/1, rows/1, recent_runs/1, dir/0]).
-export([percentile/2, bucket_ms/1]).   %% pure, for tests
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TAB, eagent_runs).               %% {{Ts, Unique}, Row}
-define(TRACES, eagent_run_traces).      %% {{Ts, Unique}, Row with message, reply, trace}
-define(MAX_TRACES, 300).
-define(RETENTION_MS, 30 * 86_400_000).
-define(MAX_ROWS, 200_000).
-define(SNAPSHOT_MS, 60_000).
-define(OUTCOME_LOOKUPS, 2_000).         %% unscored runs resolved per summary

%% -- API ----------------------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Never fails the caller: statistics are not worth a lost answer.
-spec record(map()) -> ok.
record(Row) ->
    catch gen_server:cast(?MODULE, {record, Row#{ts => maps:get(ts, Row, now_ms())}}),
    count(Row),
    ok.

%% the run in eagent_metrics (GET /metrics)
count(Row) ->
    Inst = maps:get(instance, Row, null),
    Path = maps:get(path, Row, null),
    eagent_metrics:inc(eagent_runs_total, [{instance, Inst}, {path, Path}]),
    maps:get(error, Row, false) =:= true andalso eagent_metrics:inc(eagent_run_errors_total, [{instance, Inst}]),
    maps:get(escalated, Row, false) =:= true andalso eagent_metrics:inc(eagent_escalations_total, [{instance, Inst}]),
    case maps:get(duration_ms, Row, null) of
        Ms when is_integer(Ms) -> eagent_metrics:observe(eagent_run_duration_seconds, [{path, Path}], Ms / 1000);
        _ -> ok
    end.

%% Opts: window_ms (default 24 h), instance (binary, default all).
-spec summary(map()) -> map().
summary(Opts) ->
    Window = maps:get(window_ms, Opts, 86_400_000),
    Now = now_ms(),
    From = Now - Window,
    Inst = maps:get(instance, Opts, all),
    Rows0 = [R || {_, R} <- ets:select(?TAB, [{{{'$1', '_'}, '_'}, [{'>=', '$1', From}], ['$_']}]),
                  eagent_scope:match(Inst, maps:get(instance, R))],
    Rows = with_outcomes(Rows0),
    Bucket = bucket_ms(Window),
    Fast = [R || #{path := fast} = R <- Rows],
    Deep = [R || #{path := deep} = R <- Rows],
    Template = [R || #{path := template} = R <- Rows],
    Ok = [R || R <- Rows, not maps:get(error, R, false)],
    Procs = procedures(Inst),
    #{window_ms => Window, bucket_ms => Bucket, generated_at => Now, from => From,
      instance => case Inst of all -> null; {prefix, P} -> <<P/binary, "*">>; I -> I end,
      totals => #{runs => length(Rows), fast => length(Fast), deep => length(Deep),
                  template => length(Template),
                  escalated => length([R || #{escalated := true} = R <- Rows]),
                  errors => length(Rows) - length(Ok),
                  local_share => share(length(Fast), length(Ok))},
      latency => #{fast  => lat([D || #{duration_ms := D} <- Fast]),
                   deep  => lat([D || #{duration_ms := D, error := false} <- Deep]),
                   template => lat([D || #{duration_ms := D} <- Template]),
                   model => lat([M || #{model_ms := M} <- Deep, is_integer(M)])},
      series => series(Rows, From, Now, Bucket),
      outcomes => #{fast => outcome_counts(Fast), deep => outcome_counts(Deep)},
      escalations => top([maps:get(escalated_reason, R, <<"other">>) || #{escalated := true} = R <- Rows]),
      learning => learning(Procs),
      quality => quality(Rows),
      instances => instances(Rows, Procs, Inst)}.

%% The rows of a window, oldest first, with their outcomes (as summary/1
%% counts them). Opts: window_ms (default 24 h), instance (default all).
-spec rows(map()) -> [map()].
rows(Opts) ->
    From = now_ms() - maps:get(window_ms, Opts, 86_400_000),
    Inst = maps:get(instance, Opts, all),
    with_outcomes([R || {_, R} <- ets:select(?TAB, [{{{'$1', '_'}, '_'}, [{'>=', '$1', From}], ['$_']}]),
                        eagent_scope:match(Inst, maps:get(instance, R))]).

%% How answers were founded (eagent_quality), over the runs that have it.
quality(Rows) ->
    Qs = [Q || #{quality := Q} <- Rows, is_map(Q)],
    N = fun(K) -> length([x || #{K := true} <- Qs]) end,
    #{runs => length(Qs), read_data => N(read_data), used_docs => N(used_docs),
      cited_source => N(cited_source), unfounded_value => N(unfounded_value),
      said_unknown => N(said_unknown)}.

%% The latest runs with their phase trace, newest first.
%% Opts: instance => Id | {prefix, P} (eagent_scope), limit (default 50).
-spec recent_runs(map()) -> [map()].
recent_runs(Opts) ->
    Inst = maps:get(instance, Opts, all),
    Limit = maps:get(limit, Opts, 50),
    Rows = [R#{id => run_key(K)} || {K, R} <- lists:reverse(ets:tab2list(?TRACES)),
                                    eagent_scope:match(Inst, maps:get(instance, R))],
    with_outcomes(lists:sublist(Rows, Limit)).

run_key({Ts, U}) -> iolist_to_binary([integer_to_binary(Ts), "-", integer_to_binary(abs(U))]).

dir() ->
    case os:getenv("AGENTS_STATS_DIR") of
        D when is_list(D), D =/= "" -> D;
        _ -> application:get_env(agents, stats_dir, undefined)   %% none: in memory
    end.

%% -- Pure helpers -------------------------------------------------------------

%% Nearest-rank percentile of a list of numbers; null for none.
-spec percentile([number()], number()) -> number() | null.
percentile([], _P) -> null;
percentile(L, P) ->
    S = lists:sort(L),
    lists:nth(max(1, min(length(S), ceil(P / 100 * length(S)))), S).

%% Column width for a window: about 24-48 columns.
-spec bucket_ms(pos_integer()) -> pos_integer().
bucket_ms(W) when W =< 3_600_000      -> 120_000;       %% 1 h  -> 2 min
bucket_ms(W) when W =< 86_400_000     -> 3_600_000;     %% 24 h -> 1 h
bucket_ms(W) when W =< 7 * 86_400_000 -> 6 * 3_600_000; %% 7 d  -> 6 h
bucket_ms(_)                          -> 86_400_000.    %% 30 d -> 1 day

%% -- gen_server ---------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),
    Dir = case ets_snapshot:usable_dir(dir()) of
        undefined ->
            logger:warning("[eagent_stats] ~s not writable: statistics kept in memory only", [dir()]),
            undefined;
        D -> D
    end,
    _ = ets_snapshot:restore(?TAB, Dir, fun() ->
            ets:new(?TAB, [named_table, ordered_set, public, {read_concurrency, true}]) end),
    _ = ets_snapshot:restore(?TRACES, Dir, fun() ->
            ets:new(?TRACES, [named_table, ordered_set, public, {read_concurrency, true}]) end),
    erlang:send_after(?SNAPSHOT_MS, self(), snapshot),
    {ok, #{dir => Dir}}.

handle_call(_Req, _From, S) -> {reply, {error, unknown_request}, S}.

handle_cast({record, #{ts := Ts} = Row0}, S) ->
    Key = {Ts, erlang:unique_integer([monotonic])},
    Row = maps:without([message, reply, trace], Row0),
    ets:insert(?TAB, {Key, Row}),
    case maps:is_key(trace, Row0) of
        true ->
            ets:insert(?TRACES, {Key, Row0}),
            case ets:info(?TRACES, size) > ?MAX_TRACES of
                true -> ets:delete(?TRACES, ets:first(?TRACES));
                false -> ok
            end;
        false -> ok
    end,
    {noreply, S};
handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info(snapshot, #{dir := Dir} = S) ->
    prune(),
    save(Dir),
    erlang:send_after(?SNAPSHOT_MS, self(), snapshot),
    {noreply, S};
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, #{dir := Dir}) -> save(Dir).
code_change(_OldVsn, S, _Extra) -> {ok, S}.

%% -- Internal -----------------------------------------------------------------

prune() ->
    Cut = now_ms() - ?RETENTION_MS,
    ets:select_delete(?TAB, [{{{'$1', '_'}, '_'}, [{'<', '$1', Cut}], [true]}]),
    case ets:info(?TAB, size) - ?MAX_ROWS of
        Over when Over > 0 -> drop_oldest(Over);
        _ -> ok
    end.

drop_oldest(0) -> ok;
drop_oldest(N) ->
    case ets:first(?TAB) of
        '$end_of_table' -> ok;
        K -> ets:delete(?TAB, K), drop_oldest(N - 1)
    end.

save(undefined) -> ok;
save(Dir) ->
    case ets_snapshot:save([?TAB, ?TRACES], Dir) of
        ok -> ok;
        Err -> logger:warning("[eagent_stats] snapshot to ~s failed: ~p", [Dir, Err])
    end.

%% Outcomes are scored after the run (metrics settle, a person answers):
%% look up the newest unscored ones and keep what is final.
with_outcomes(Rows) ->
    Unscored = lists:sublist(lists:reverse([R || R <- Rows, needs_outcome(R)]), ?OUTCOME_LOOKUPS),
    Found = maps:from_list([{Id, O} || #{run_id := Id} <- Unscored,
                                       O <- [fast_path:outcome(Id)], O =/= unknown]),
    [case maps:find(maps:get(run_id, R, null), Found) of
         {ok, O} ->
             final(O) andalso remember_outcome(R, O),
             R#{outcome => O};
         error -> R
     end || R <- Rows].

needs_outcome(#{run_id := Id} = R) when is_binary(Id) -> not final(maps:get(outcome, R, pending));
needs_outcome(_) -> false.

final(O) -> lists:member(O, [success, failure, partial]).

remember_outcome(#{ts := Ts, run_id := Id}, O) ->
    [ets:insert(?TAB, {K, Row#{outcome => O}})
     || {K, #{run_id := RId} = Row} <- ets:select(?TAB, [{{{Ts, '_'}, '_'}, [], ['$_']}]), RId =:= Id],
    true.

series(Rows, From, Now, Bucket) ->
    Start = From - (From rem Bucket),
    Keys = lists:seq(Start, Now, Bucket),
    By = lists:foldl(fun(#{ts := Ts} = R, Acc) ->
             K = Ts - (Ts rem Bucket),
             maps:update_with(K, fun(L) -> [R | L] end, [R], Acc)
         end, #{}, Rows),
    [begin
         Rs = maps:get(K, By, []),
         F = [D || #{path := fast, duration_ms := D} <- Rs],
         Dp = [D || #{path := deep, duration_ms := D, error := false} <- Rs],
         #{t => K, fast => length(F), deep => length([x || #{path := deep} <- Rs]),
           template => length([x || #{path := template} <- Rs]),
           escalated => length([x || #{escalated := true} <- Rs]),
           fast_p50 => percentile(F, 50), deep_p50 => percentile(Dp, 50)}
     end || K <- Keys].

lat(L) ->
    #{count => length(L), p50 => percentile(L, 50), p95 => percentile(L, 95)}.

outcome_counts(Rows) ->
    Zero = #{success => 0, partial => 0, failure => 0, pending => 0, unknown => 0},
    lists:foldl(fun(R, Acc) ->
        O = case {maps:get(outcome, R, undefined), maps:get(run_id, R, null)} of
            {X, _} when X =:= success; X =:= partial; X =:= failure; X =:= pending -> X;
            {_, Id} when is_binary(Id) -> pending;
            _ -> unknown
        end,
        maps:update_with(O, fun(N) -> N + 1 end, Acc)
    end, Zero, Rows).

top(Reasons) ->
    Counts = lists:foldl(fun(R, A) -> maps:update_with(R, fun(N) -> N + 1 end, 1, A) end, #{}, Reasons),
    [#{reason => R, count => N} || {R, N} <- lists:reverse(lists:keysort(2, maps:to_list(Counts)))].

procedures(all) ->
    lists:append([catch_list(fun() -> procedure_store:list(Id) end)
                  || #{<<"id">> := Id} <- catch_list(fun profile_list/0)]);
procedures(Inst) ->
    catch_list(fun() -> procedure_store:list(Inst) end).

profile_list() ->
    [P || P <- device_profiles:list_profiles(), is_map(P)].

%% How quickly instances learn: from a request's first model answer to the
%% procedure being trusted (committed) and to its first local answer, and
%% how many model runs that took.
learning(Procs) ->
    Count = fun(S) -> length([P || #{<<"status">> := X} = P <- Procs, X =:= S]) end,
    %% learning speed: only what was learned, not what a product shipped (seeds)
    Learned = [P || P <- Procs, not maps:is_key(<<"seed_id">>, P)],
    ToCommit = [C - Cr || #{<<"committed_at">> := C, <<"created_at">> := Cr} <- Learned, is_integer(C)],
    ToLocal = [F - Cr || #{<<"first_fast_at">> := F, <<"created_at">> := Cr} <- Learned, is_integer(F)],
    Runs = [N || #{<<"model_runs_to_commit">> := N} <- Learned, is_integer(N)],
    #{procedures => #{progenitor => Count(<<"progenitor">>), committed => Count(<<"committed">>),
                      mature => Count(<<"mature">>), retired => Count(<<"retired">>),
                      awaiting_approval => Count(<<"awaiting_approval">>),
                      seeded => length(Procs) - length(Learned)},
      time_to_trusted_ms => #{p50 => percentile(ToCommit, 50), count => length(ToCommit)},
      time_to_local_ms => #{p50 => percentile(ToLocal, 50), count => length(ToLocal)},
      model_runs_to_trusted => #{p50 => percentile(Runs, 50), count => length(Runs)}}.

instances(Rows, Procs, Inst) ->
    Profiles = maps:from_list([{Id, P} || #{<<"id">> := Id} = P <- catch_list(fun profile_list/0)]),
    ByInst = lists:foldl(fun(#{instance := I} = R, A) ->
                 maps:update_with(I, fun(L) -> [R | L] end, [R], A)
             end, #{}, Rows),
    Ids = lists:usort(maps:keys(ByInst) ++ [I || I <- maps:keys(Profiles), eagent_scope:match(Inst, I)]),
    lists:sort(fun(A, B) -> maps:get(runs, A) >= maps:get(runs, B) end,
      [begin
           Rs = maps:get(I, ByInst, []),
           P = maps:get(I, Profiles, #{}),
           F = [R || #{path := fast} = R <- Rs],
           D = [R || #{path := deep} = R <- Rs],
           Scored = [O || R <- Rs, O <- [maps:get(outcome, R, undefined)], O =:= success orelse O =:= failure],
           Mine = [Pr || #{<<"instance">> := X} = Pr <- Procs, X =:= I],
           #{id => I, name => maps:get(<<"name">>, P, I), kind => maps:get(<<"kind">>, P, null),
             runs => length(Rs), fast => length(F), deep => length(D),
             template => length([x || #{path := template} <- Rs]),
             local_share => share(length(F), length(Rs)),
             fast_p50 => percentile([X || #{duration_ms := X} <- F], 50),
             deep_p50 => percentile([X || #{duration_ms := X, error := false} <- D], 50),
             success_rate => share(length([x || success <- Scored]), length(Scored)),
             scored => length(Scored),
             procedures => maps:get(procedures, learning(Mine)),
             quality => quality(Rs),
             last_at => case Rs of [] -> null; _ -> lists:max([T || #{ts := T} <- Rs]) end}
       end || I <- Ids]).

share(_, 0) -> null;
share(A, B) -> round(A / B * 1000) / 1000.

catch_list(F) ->
    try F() of L when is_list(L) -> L; _ -> [] catch _:_ -> [] end.

now_ms() -> erlang:system_time(millisecond).
