%% learn_evaluator.erl — Batch evaluation runner
%%
%% Mirrors: agentlearn/evaluator.py  class EvalRunner
%%
%% Runs an agent fun against a list of eval cases concurrently
%% (one process per case, bounded by a semaphore), scores each output
%% via the configured signal module, and returns an EvalRunReport.

-module(learn_evaluator).

-include("learn.hrl").

-export([
    run/4,
    compare/2,
    import_csv/1
]).

-define(DEFAULT_CONCURRENCY, 5).
-define(DEFAULT_PASS_THRESHOLD, 0.7).

%% ---------------------------------------------------------------------------
%% run/4
%%
%% AgentFun  :: fun((binary()) -> binary())
%% Cases     :: [#eval_case{}]
%% SignalMod :: module implementing learn_signal behaviour
%% Opts      :: map()
%%   name            => binary()
%%   pass_threshold  => float()  default 0.7
%%   concurrency     => pos_integer() default 5
%% ---------------------------------------------------------------------------

-spec run(fun(), [#eval_case{}], module(), map()) -> #eval_run_report{}.
run(AgentFun, Cases, SignalMod, Opts) ->
    T0          = erlang:system_time(millisecond),
    RunId       = learn_utils:new_id(),
    Name        = maps:get(name, Opts, iolist_to_binary(
                    ["eval_", learn_utils:short_id(RunId)])),
    PassThr     = maps:get(pass_threshold, Opts, ?DEFAULT_PASS_THRESHOLD),
    Concurrency = maps:get(concurrency, Opts, ?DEFAULT_CONCURRENCY),

    Results = run_parallel(AgentFun, Cases, SignalMod, Concurrency),

    Scores   = [R#eval_result.score  || R <- Results, R#eval_result.error =:= undefined],
    Passed   = length([R || R <- Results, R#eval_result.passed]),
    Failed   = length([R || R <- Results, not R#eval_result.passed,
                            R#eval_result.error =:= undefined]),
    Errored  = length([R || R <- Results, R#eval_result.error =/= undefined]),
    Total    = length(Results),

    TagStats = compute_tag_stats(Results, Cases),

    #eval_run_report{
        run_id       = RunId,
        name         = Name,
        created_at   = erlang:system_time(millisecond),
        total_cases  = Total,
        passed       = Passed,
        failed       = Failed,
        errored      = Errored,
        accuracy     = safe_div(Passed, Total),
        avg_score    = case Scores of [] -> 0.0; _ -> avg(Scores) end,
        min_score    = case Scores of [] -> 0.0; _ -> lists:min(Scores) end,
        max_score    = case Scores of [] -> 0.0; _ -> lists:max(Scores) end,
        duration_ms  = erlang:system_time(millisecond) - T0,
        tag_stats    = TagStats,
        results      = Results,
        pass_threshold = PassThr,
        signal_source  = atom_to_binary(SignalMod)
    }.

%% ---------------------------------------------------------------------------
%% compare/2 — diff two eval run reports
%% ---------------------------------------------------------------------------

-spec compare(#eval_run_report{}, #eval_run_report{}) -> #eval_comparison{}.
compare(Baseline, Treatment) ->
    %% Index treatment results by task_input for O(1) lookup
    TIndex = maps:from_list([
        {R#eval_result.task_input, R} || R <- Treatment#eval_run_report.results
    ]),

    {Regressions, Improvements} = lists:foldl(
        fun(BRes, {R, I}) ->
            case maps:get(BRes#eval_result.task_input, TIndex, undefined) of
                undefined -> {R, I};
                TRes ->
                    Delta = TRes#eval_result.score - BRes#eval_result.score,
                    Entry = #{
                        task_input => BRes#eval_result.task_input,
                        baseline   => BRes#eval_result.score,
                        treatment  => TRes#eval_result.score,
                        delta      => Delta
                    },
                    if Delta < -0.05 -> {[Entry | R], I};
                       Delta >  0.05 -> {R, [Entry | I]};
                       true          -> {R, I}
                    end
            end
        end,
        {[], []},
        Baseline#eval_run_report.results
    ),

    AccDelta   = Treatment#eval_run_report.accuracy - Baseline#eval_run_report.accuracy,
    ScoreDelta = Treatment#eval_run_report.avg_score - Baseline#eval_run_report.avg_score,

    #eval_comparison{
        baseline_run_id   = Baseline#eval_run_report.run_id,
        treatment_run_id  = Treatment#eval_run_report.run_id,
        baseline_accuracy = Baseline#eval_run_report.accuracy,
        treatment_accuracy= Treatment#eval_run_report.accuracy,
        accuracy_delta    = AccDelta,
        baseline_avg_score= Baseline#eval_run_report.avg_score,
        treatment_avg_score= Treatment#eval_run_report.avg_score,
        score_delta       = ScoreDelta,
        regressions       = Regressions,
        improvements      = Improvements
    }.

%% ---------------------------------------------------------------------------
%% import_csv/1 — read a CSV file → list of eval_case records
%%
%% Expected columns: task_input, expected_output (opt), judge_prompt (opt), tags (opt)
%% ---------------------------------------------------------------------------

-spec import_csv(file:filename()) -> [#eval_case{}].
import_csv(Path) ->
    {ok, Data} = file:read_file(Path),
    Lines = binary:split(Data, <<"\n">>, [global, trim_all]),
    case Lines of
        [] -> [];
        [Header | Rows] ->
            Cols = [string:trim(C) || C <- binary:split(Header, <<",">>, [global])],
            ColIdx = lists:foldl(fun({Col, Idx}, Acc) ->
                maps:put(Col, Idx, Acc)
            end, #{}, lists:zip(Cols, lists:seq(0, length(Cols) - 1))),
            Now = erlang:system_time(millisecond),
            lists:filtermap(fun(Row) ->
                Fields = binary:split(Row, <<",">>, [global]),
                case get_field(Fields, <<"task_input">>, ColIdx) of
                    <<>> -> false;
                    TaskInput ->
                        {true, #eval_case{
                            eval_id         = learn_utils:new_id(),
                            task_input      = TaskInput,
                            expected_output = get_field_opt(Fields, <<"expected_output">>, ColIdx),
                            judge_prompt    = get_field_opt(Fields, <<"judge_prompt">>, ColIdx),
                            tags            = parse_tags(
                                                get_field(Fields, <<"tags">>, ColIdx)),
                            source          = <<"csv">>,
                            created_at      = Now
                        }}
                end
            end, Rows)
    end.

%% ===========================================================================
%% Internal
%% ===========================================================================

run_parallel(AgentFun, Cases, SignalMod, Concurrency) ->
    Parent   = self(),
    Semaphore = spawn(fun() -> semaphore_loop(Concurrency) end),
    Workers  = [spawn(fun() ->
        acquire(Semaphore),
        Result = run_single_case(AgentFun, Case, SignalMod),
        release(Semaphore),
        Parent ! {eval_result, Idx, Result}
    end) || {Idx, Case} <- lists:zip(lists:seq(1, length(Cases)), Cases)],

    Results = collect_results(length(Workers), length(Cases)),
    exit(Semaphore, kill),
    Results.

collect_results(0, _Total) -> [];
collect_results(N, Total) ->
    receive
        {eval_result, _Idx, Result} ->
            [Result | collect_results(N - 1, Total)]
    after 300_000 ->
        logger:error("Eval timed out waiting for results"),
        []
    end.

run_single_case(AgentFun, Case, SignalMod) ->
    T0 = erlang:system_time(millisecond),
    try
        Output = AgentFun(Case#eval_case.task_input),
        %% Build minimal trace for signal evaluation
        FakeTrace = #trace{
            trace_id     = learn_utils:new_id(),
            task_input   = Case#eval_case.task_input,
            final_output = coerce_binary(Output),
            created_at   = T0
        },
        Outcome = try SignalMod:evaluate(FakeTrace)
                  catch _:_ -> #outcome{status = ?OUTCOME_PARTIAL, score = 0.5} end,
        Score   = case Outcome#outcome.score of undefined -> 0.5; S -> S end,
        #eval_result{
            eval_id     = Case#eval_case.eval_id,
            task_input  = Case#eval_case.task_input,
            expected_output = Case#eval_case.expected_output,
            agent_output= coerce_binary(Output),
            score       = Score,
            passed      = Score >= ?DEFAULT_PASS_THRESHOLD,
            tags        = Case#eval_case.tags,
            duration_ms = erlang:system_time(millisecond) - T0
        }
    catch E:R:Stack ->
        logger:warning("Eval case error: ~p:~p ~p", [E, R, Stack]),
        #eval_result{
            eval_id     = Case#eval_case.eval_id,
            task_input  = Case#eval_case.task_input,
            score       = 0.0,
            passed      = false,
            tags        = Case#eval_case.tags,
            duration_ms = erlang:system_time(millisecond) - T0,
            error       = iolist_to_binary(io_lib:format("~p:~p", [E, R]))
        }
    end.

%% ---------------------------------------------------------------------------
%% Semaphore process — limits concurrent workers
%% ---------------------------------------------------------------------------
semaphore_loop(0) ->
    receive release -> semaphore_loop(1) end;
semaphore_loop(N) when N > 0 ->
    receive
        {acquire, Caller} ->
            Caller ! acquired,
            semaphore_loop(N - 1);
        release ->
            semaphore_loop(N + 1)
    end.

acquire(Semaphore) ->
    Semaphore ! {acquire, self()},
    receive acquired -> ok end.

release(Semaphore) ->
    Semaphore ! release.

%% ---------------------------------------------------------------------------
%% Tag statistics
%% ---------------------------------------------------------------------------
compute_tag_stats(Results, Cases) ->
    %% Build task_input → tags index from cases
    TagIdx = maps:from_list([
        {C#eval_case.task_input, C#eval_case.tags} || C <- Cases
    ]),
    lists:foldl(fun(R, Acc) ->
        Tags = maps:get(R#eval_result.task_input, TagIdx, []),
        lists:foldl(fun(Tag, A) ->
            #{passed := P, total := T} = maps:get(Tag, A,
                #{passed => 0, total => 0}),
            maps:put(Tag, #{
                passed => P + (if R#eval_result.passed -> 1; true -> 0 end),
                total  => T + 1
            }, A)
        end, Acc, Tags)
    end, #{}, Results).

%% ---------------------------------------------------------------------------
%% CSV helpers
%% ---------------------------------------------------------------------------
get_field(Fields, ColName, ColIdx) ->
    case maps:get(ColName, ColIdx, undefined) of
        undefined -> <<>>;
        Idx when Idx < length(Fields) ->
            string:trim(lists:nth(Idx + 1, Fields));
        _ -> <<>>
    end.

get_field_opt(Fields, ColName, ColIdx) ->
    case get_field(Fields, ColName, ColIdx) of
        <<>> -> undefined;
        V    -> V
    end.

parse_tags(<<>>) -> [];
parse_tags(TagsStr) ->
    [string:trim(T) || T <- binary:split(TagsStr, <<"|">>, [global]), T =/= <<>>].

coerce_binary(B) when is_binary(B) -> B;
coerce_binary(L) when is_list(L)   -> iolist_to_binary(L);
coerce_binary(X)                   -> iolist_to_binary(io_lib:format("~p", [X])).

avg([]) -> 0.0;
avg(Xs) -> lists:sum(Xs) / length(Xs).

safe_div(_, 0) -> 0.0;
safe_div(A, B) -> A / B.
