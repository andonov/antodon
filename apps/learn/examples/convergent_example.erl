%% examples/convergent_example.erl
%%
%% Demonstrates the Mandelbrot-inspired convergent solver.
%% Run with: rebar3 shell
%%           c("examples/convergent_example.erl"). convergent_example:run().

-module(convergent_example).
-include("learn.hrl").
-export([run/0, run/1]).

-define(VLLM_URL, <<"http://localhost:8000/v1">>).
-define(MODEL,    <<"meta-llama/Llama-3.1-8B-Instruct">>).

run() -> run(#{}).

run(Opts) ->
    io:format("~n=== Convergent Solver (Mandelbrot-style) ===~n~n"),

    setup(),

    {ok, Engine} = learn_engine:start_link(#engine_config{
        model         = ?MODEL,
        vllm_base_url = ?VLLM_URL,
        injector_mod  = learn_kstore_injector,
        analyzer_mod  = learn_vllm_analyzer,
        signal_mod    = learn_vllm_judge
    }),

    SolverConfig = #{
        engine    => Engine,
        threshold => maps:get(threshold, Opts, 0.88),
        epsilon   => maps:get(epsilon,   Opts, 0.02),
        window    => maps:get(window,    Opts, 3),
        max_iter  => maps:get(max_iter,  Opts, 8),
        max_depth => maps:get(max_depth, Opts, 2)
    },

    Goals = [
        <<"Write a concise Erlang gen_server tutorial with a working code example">>,
        <<"Explain OTP supervision trees: what they are, why they matter, and show a basic tree">>,
        <<"Compare Erlang processes vs OS threads: when to use each and why">>
    ],

    Results = lists:map(fun(Goal) ->
        io:format("~n~s~n", [binary:copy(<<"─">>, 55)]),
        io:format("GOAL: ~s~n~n", [Goal]),

        T0 = erlang:system_time(millisecond),
        R  = learn_convergent_solver:solve(Goal, SolverConfig),
        Ms = erlang:system_time(millisecond) - T0,

        %% Print iteration trajectory (the Mandelbrot path)
        io:format("TRAJECTORY (~w iterations, ~wms):~n",
                  [length(R#convergent_result.iterations), Ms]),
        lists:foreach(fun(I) ->
            Bar   = progress_bar(I#iteration.score, 20),
            Delta = io_lib:format("~+.3f", [I#iteration.delta]),
            io:format("  iter ~w │~s│ ~.2f  Δ~s  ~s~n",
                      [I#iteration.n, Bar, I#iteration.score, Delta,
                       clip(I#iteration.direction, 40)])
        end, R#convergent_result.iterations),

        io:format("~nSTOP REASON:  ~p~n", [R#convergent_result.stop_reason]),
        io:format("FINAL SCORE:  ~.2f~n",  [R#convergent_result.final_score]),
        io:format("CONVERGED:    ~p~n~n",   [R#convergent_result.converged]),
        io:format("OUTPUT (first 250 chars):~n~s~n",
                  [clip(R#convergent_result.final_output, 250)]),
        R
    end, Goals),

    %% Show what the learning cycle learned from the iteration trajectories
    timer:sleep(500),
    io:format("~n~n~s~n", [binary:copy(<<"═">>, 55)]),
    io:format("LEARNING FROM TRAJECTORIES~n~n"),

    S0 = learn:status(Engine),
    io:format("Unanalyzed traces: ~w~n", [S0#engine_status.traces_unanalyzed]),

    %% Add eval cases so validation works properly
    learn:eval_add(Engine, <<"What is a gen_server?">>,
                        #{expected_output => <<"OTP stateful server behaviour">>}),
    learn:eval_add(Engine, <<"What is a supervisor?">>,
                        #{expected_output => <<"manages child process lifecycle">>}),

    Report = learn:learn(Engine),
    io:format("Analyzed:  ~w traces~n", [Report#learning_report.traces_analyzed]),
    io:format("Generated: ~w candidates~n", [Report#learning_report.candidates_generated]),
    io:format("Promoted:  ~w rules~n~n", [Report#learning_report.candidates_promoted]),

    %% Show promoted rules
    Items = learn:knowledge_list(Engine, <<"active">>),
    case Items of
        [] ->
            io:format("No rules promoted yet (need more traces).~n~n");
        _ ->
            io:format("LEARNED RULES (~w):~n", [length(Items)]),
            lists:foreach(fun(I) ->
                io:format("  [~p] ~s~n",
                          [I#knowledge_item.fix_type,
                           clip(I#knowledge_item.content, 80)])
            end, lists:sublist(Items, 3))
    end,

    %% Re-run first goal — now with knowledge injected into z₀
    io:format("~nRE-RUNNING WITH LEARNED KNOWLEDGE:~n"),
    case Results of
        [First | _] ->
            R2 = learn_convergent_solver:solve(
                First#convergent_result.goal, SolverConfig),
            io:format("Before: ~.2f  After: ~.2f  Δ = ~+.2f~n",
                      [First#convergent_result.final_score,
                       R2#convergent_result.final_score,
                       R2#convergent_result.final_score - First#convergent_result.final_score]),
            io:format("Iterations before: ~w  After: ~w~n",
                      [length(First#convergent_result.iterations),
                       length(R2#convergent_result.iterations)]);
        [] -> ok
    end,

    io:format("~n=== Done ===~n"),
    {ok, Engine}.

%% ---------------------------------------------------------------------------
setup() ->
    [application:ensure_all_started(A)
     || A <- [crypto, ssl, inets, hackney, jiffy, learn]],
    learn_llm_cfg:set(#{
        chat_url => ?VLLM_URL,
        api_key  => <<"none">>,
        model    => ?MODEL
    }),
    case whereis(learn_store) of
        undefined -> learn_kstore:start_link();
        _         -> ok
    end.

%% ASCII progress bar  [████░░░░░░░░░░░░░░░░]
progress_bar(Score, Width) ->
    Filled = round(Score * Width),
    Empty  = Width - Filled,
    iolist_to_binary([
        binary:copy(<<"█">>, max(0, Filled)),
        binary:copy(<<"░">>, max(0, Empty))
    ]).

clip(B, N) when is_binary(B), byte_size(B) =< N -> B;
clip(B, N) when is_binary(B) -> <<(binary:part(B, 0, N))/binary, "...">>;
clip(X, N) -> clip(iolist_to_binary(io_lib:format("~p", [X])), N).
