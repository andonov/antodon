%% examples/recursive_example.erl
%%
%% Shows the recursive learning loop in action:
%%
%%   run("Write a comprehensive guide to Erlang gen_server")
%%    │
%%    ├─ PLAN:    [intro, concept, code_example, testing, summary]
%%    │
%%    ├─ EXECUTE: each subtask → vLLM → #subtask_result{}
%%    │            code_example → needs_planning=true → recurse:
%%    │              PLAN:    [basic_callback, state_management, error_handling]
%%    │              EXECUTE: each subtask → vLLM
%%    │              OBSERVE: complete? → yes
%%    │
%%    ├─ OBSERVE: guide complete? → "missing error handling examples"
%%    │
%%    └─ RECURSE: re-plan with feedback → better guide
%%
%%
%% Run: rebar3 shell
%%      c("examples/recursive_example.erl"). recursive_example:run().

-module(recursive_example).
-include("learn.hrl").
-export([run/0, run/1]).

-define(VLLM_URL, <<"http://localhost:8000/v1">>).
-define(MODEL,    <<"meta-llama/Llama-3.1-8B-Instruct">>).

run() -> run(#{}).

run(Opts) ->
    io:format("~n=== Recursive Learning Agent ===~n~n"),

    %% ── 1. Start services ─────────────────────────────────────────────────
    [application:ensure_all_started(A)
     || A <- [crypto, ssl, inets, hackney, jiffy, learn]],

    learn_llm_cfg:set(#{
        chat_url => ?VLLM_URL,
        api_key  => <<"none">>,
        model    => ?MODEL
    }),

    case whereis(learn_store) of
        undefined -> learn_kstore:start_link();
        _Pid      -> ok
    end,

    %% ── 2. Start agentlearn engine ────────────────────────────────────────
    {ok, Engine} = learn_engine:start_link(#engine_config{
        model         = ?MODEL,
        vllm_base_url = ?VLLM_URL,
        vllm_api_key  = <<"none">>,
        injector_mod  = learn_kstore_injector,
        analyzer_mod  = learn_vllm_analyzer,
        signal_mod    = learn_vllm_judge,
        validator_mod = learn_statistical_validator
    }),

    %% ── 3. Start recursive agent ─────────────────────────────────────────
    {ok, Agent} = learn_recursive_agent:start_link(#{
        engine    => Engine,
        max_depth => maps:get(max_depth, Opts, 3),
        strategy  => maps:get(strategy,  Opts, auto)
    }),
    io:format("[setup] Engine=~p  RecursiveAgent=~p~n~n", [Engine, Agent]),

    %% ── 4. Run a complex goal (depth 3, subtasks, potential re-plan) ──────
    Goals = maps:get(goals, Opts, [
        <<"Write a comprehensive Erlang gen_server tutorial with code examples">>,
        <<"Explain and compare sequential vs parallel execution strategies in Erlang OTP">>,
        <<"Design a fault-tolerant supervision tree for a web service in Erlang">>
    ]),

    Results = lists:map(fun(Goal) ->
        io:format("~n─────────────────────────────────────────~n"),
        io:format("GOAL: ~s~n", [Goal]),
        io:format("─────────────────────────────────────────~n"),

        T0 = erlang:system_time(millisecond),
        R  = learn_recursive_agent:run(Agent, Goal),
        Ms = erlang:system_time(millisecond) - T0,

        io:format("~nRESULT:~n"),
        io:format("  Success:    ~p~n",  [R#recursive_result.success]),
        io:format("  Score:      ~.2f~n",[R#recursive_result.score]),
        io:format("  Depth used: ~w~n",  [R#recursive_result.depth_used]),
        io:format("  Attempts:   ~w~n",  [R#recursive_result.attempts]),
        io:format("  Subtasks:   ~w~n",  [length(R#recursive_result.subtask_results)]),
        io:format("  Duration:   ~wms~n",[Ms]),
        io:format("~nOUTPUT (first 300 chars):~n~s~n",
                  [clip(R#recursive_result.final_output, 300)]),

        %% Show subtask breakdown
        io:format("~nSUBTASK BREAKDOWN:~n"),
        lists:foreach(fun(SR) ->
            Icon = case SR#subtask_result.success of true -> <<"✓">>; _ -> <<"✗">> end,
            io:format("  ~s [~.2f] ~s~n",
                      [Icon, SR#subtask_result.score,
                       clip(SR#subtask_result.description, 60)])
        end, R#recursive_result.subtask_results),
        R
    end, Goals),

    %% ── 5. Trigger learning cycle ─────────────────────────────────────────
    timer:sleep(500),  %% let async traces settle
    io:format("~n~n=== Running learning cycle ===~n"),
    S0 = learn:status(Engine),
    io:format("  Unanalyzed traces: ~w~n", [S0#engine_status.traces_unanalyzed]),

    case S0#engine_status.traces_unanalyzed > 0 of
        true ->
            Report = learn:learn(Engine),
            io:format("  Analyzed:  ~w traces~n",
                      [Report#learning_report.traces_analyzed]),
            io:format("  Generated: ~w candidates~n",
                      [Report#learning_report.candidates_generated]),
            io:format("  Promoted:  ~w rules~n",
                      [Report#learning_report.candidates_promoted]);
        false ->
            io:format("  (no new traces to analyze)~n")
    end,

    %% ── 6. Show what was learned ─────────────────────────────────────────
    S1    = learn:status(Engine),
    Items = learn:knowledge_list(Engine, <<"active">>),
    io:format("~n=== Learned knowledge (~w active rules) ===~n",
              [S1#engine_status.knowledge_active]),
    lists:foreach(fun(I) ->
        io:format("  [~p] ~s~n    → applies when: ~s~n",
                  [I#knowledge_item.fix_type,
                   clip(I#knowledge_item.content, 80),
                   clip(I#knowledge_item.applies_when, 60)])
    end, lists:sublist(Items, 5)),

    %% ── 7. Run the best goal again — knowledge is now injected ───────────
    case Results of
        [First | _] ->
            io:format("~n=== Re-running first goal WITH learned knowledge ===~n"),
            Goal2 = First#recursive_result.goal,
            io:format("GOAL: ~s~n", [Goal2]),
            R2 = learn_recursive_agent:run(Agent, Goal2),
            io:format("RESULT: success=~p  score=~.2f  (was ~.2f before learning)~n",
                      [R2#recursive_result.success,
                       R2#recursive_result.score,
                       First#recursive_result.score]);
        [] -> ok
    end,

    io:format("~n=== Done ===~n"),
    {ok, Engine, Agent}.

clip(B, N) when is_binary(B), byte_size(B) =< N -> B;
clip(B, N) when is_binary(B) -> <<(binary:part(B, 0, N))/binary, "...">>;
clip(X, N) -> clip(iolist_to_binary(io_lib:format("~p", [X])), N).
