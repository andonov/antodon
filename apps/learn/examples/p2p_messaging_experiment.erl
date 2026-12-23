%% examples/p2p_messaging_experiment.erl
%%
%% Experiment: build a P2P messaging system using agentlearn's recursive +
%% convergent solvers, while measuring the entire process.
%%
%% Configured for: vLLM at http://localhost:8002/v1, model "qwen3.6-Coder-Next"
%%
%% STRUCTURE OF THE EXPERIMENT
%%
%%   Phase 0 — Architecture (run_recursive)
%%     Decomposes "build a P2P messaging system" into independent subsystems:
%%     peer discovery, transport, message protocol, encryption, NAT traversal
%%
%%   Phase 1 — Build each subsystem (run_convergent, one per subsystem)
%%     Each subsystem is refined iteratively until it converges or plateaus.
%%     Metrics are recorded for every phase: iterations, scores, time.
%%
%%   Phase 2 — Learning cycle
%%     agentlearn analyzes the convergence trajectories from Phase 1 and
%%     extracts what refinement patterns worked (or didn't).
%%
%%   Phase 3 — Measure improvement
%%     Re-run ONE subsystem from Phase 1. Compare: did it converge faster
%%     or to a higher score now that knowledge has been promoted?
%%
%%   Phase 4 — Report + CSV export
%%
%% RUN:
%%   rebar3 shell
%%   c("examples/p2p_messaging_experiment.erl").
%%   p2p_messaging_experiment:run().
%%
%% Or with custom config:
%%   p2p_messaging_experiment:run(#{
%%       vllm_url => <<"http://localhost:8002/v1">>,
%%       model    => <<"qwen3.6-Coder-Next">>,
%%       max_iter => 6
%%   }).

-module(p2p_messaging_experiment).
-include("learn.hrl").
-export([run/0, run/1]).

%% ── Your environment ─────────────────────────────────────────────────────
-define(VLLM_URL, <<"http://localhost:8002/v1">>).
-define(MODEL,    <<"qwen3.6-Coder-Next">>).

run() -> run(#{}).

run(Opts) ->
    VllmUrl = maps:get(vllm_url, Opts, ?VLLM_URL),
    Model   = maps:get(model,    Opts, ?MODEL),

    io:format("~n~s~n", [sep()]),
    io:format("P2P MESSAGING SYSTEM — BUILD EXPERIMENT~n"),
    io:format("vLLM:  ~s~n", [VllmUrl]),
    io:format("Model: ~s~n", [Model]),
    io:format("~s~n~n", [sep()]),

    %% ── Setup ────────────────────────────────────────────────────────────
    setup(VllmUrl, Model, Mem0Url),
    learn_metrics:reset(),

    {ok, Engine} = learn_engine:start_link(#engine_config{
        model         = Model,
        vllm_base_url = VllmUrl,
        vllm_api_key  = <<"none">>,
        injector_mod  = learn_kstore_injector,
        analyzer_mod  = learn_vllm_analyzer,
        signal_mod    = learn_vllm_judge
    }),

    SolverCfg = #{
        engine    => Engine,
        threshold => maps:get(threshold, Opts, 0.80),
        epsilon   => maps:get(epsilon,   Opts, 0.02),
        window    => maps:get(window,    Opts, 3),
        max_iter  => maps:get(max_iter,  Opts, 6),
        max_depth => maps:get(max_depth, Opts, 1)
    },

    %% ── Phase 0: Architecture decomposition ─────────────────────────────
    io:format("PHASE 0 — Architecture decomposition~n"),
    io:format("~s~n", [string:copies("-", 60)]),

    {ok, RecAgent} = learn_recursive_agent:start_link(#{
        engine    => Engine,
        max_depth => 1   %% only decompose once at this level — subsystems
                          %% are then handled individually via convergent solve
    }),

    ArchGoal = <<"Design the high-level architecture for a peer-to-peer "
                 "messaging system in Erlang/OTP. List the core subsystems "
                 "needed (e.g. peer discovery, transport, message protocol, "
                 "encryption, NAT traversal, message routing) with a one "
                 "paragraph description of each.">>,

    T0 = erlang:system_time(millisecond),
    ArchResult = learn_recursive_agent:run(RecAgent, ArchGoal),
    learn_metrics:record_recursive(<<"architecture">>, ArchResult),

    io:format("Architecture decomposed in ~wms (depth=~w, score=~.2f)~n~n",
              [erlang:system_time(millisecond) - T0,
               ArchResult#recursive_result.depth_used,
               ArchResult#recursive_result.score]),
    print_architecture(ArchResult),

    %% ── Phase 1: Build each subsystem convergently ──────────────────────
    io:format("~nPHASE 1 — Building subsystems (convergent refinement)~n"),
    io:format("~s~n~n", [string:copies("-", 60)]),

    Subsystems = subsystem_goals(),
    BuildResults = lists:map(fun({Label, Goal}) ->
        io:format("─── ~s ───~n", [Label]),
        io:format("Goal: ~s~n", [clip(Goal, 90)]),

        R = learn_convergent_solver:solve(Goal, SolverCfg),
        learn_metrics:record_convergent(Label, R),

        print_trajectory(R),
        io:format("~n"),
        {Label, Goal, R}
    end, Subsystems),

    %% ── Phase 2: Learning cycle ──────────────────────────────────────────
    io:format("~nPHASE 2 — Learning cycle~n"),
    io:format("~s~n", [string:copies("-", 60)]),

    timer:sleep(500),
    seed_eval_cases(Engine),

    S0 = learn:status(Engine),
    io:format("Unanalyzed traces before learn: ~w~n", [S0#engine_status.traces_unanalyzed]),

    LearnT0 = erlang:system_time(millisecond),
    Report  = learn:learn(Engine),
    LearnMs = erlang:system_time(millisecond) - LearnT0,

    io:format("Learn cycle completed in ~wms~n", [LearnMs]),
    io:format("  Traces analyzed:  ~w~n", [Report#learning_report.traces_analyzed]),
    io:format("  Candidates found: ~w~n", [Report#learning_report.candidates_generated]),
    io:format("  Rules promoted:   ~w~n", [Report#learning_report.candidates_promoted]),

    Items = learn:knowledge_list(Engine, <<"active">>),
    case Items of
        [] -> io:format("  (no rules promoted — try more iterations/traces)~n");
        _  ->
            io:format("~nLearned rules:~n"),
            lists:foreach(fun(I) ->
                io:format("  [~p] ~s~n", [I#knowledge_item.fix_type,
                                          clip(I#knowledge_item.content, 80)])
            end, Items)
    end,

    %% ── Phase 3: Measure improvement — rebuild ONE subsystem ────────────
    io:format("~n~nPHASE 3 — Measuring improvement (rebuild with learned knowledge)~n"),
    io:format("~s~n", [string:copies("-", 60)]),

    {RetryLabel, RetryGoal, FirstAttempt} = hd(BuildResults),
    io:format("Re-running: ~s~n", [RetryLabel]),

    T1 = erlang:system_time(millisecond),
    SecondAttempt = learn_convergent_solver:solve(RetryGoal, SolverCfg),
    learn_metrics:record_convergent(<<RetryLabel/binary, "_retry">>, SecondAttempt),
    Ms1 = erlang:system_time(millisecond) - T1,

    print_comparison(FirstAttempt, SecondAttempt, Ms1),

    %% ── Phase 4: Final report ────────────────────────────────────────────
    learn_metrics:report(),

    CsvPath = "p2p_experiment_metrics.csv",
    learn_metrics:export_csv(CsvPath),
    io:format("Metrics exported to: ~s~n", [CsvPath]),
    io:format("  (columns: label,kind,iteration,score,delta,stop_reason,total_ms,timestamp)~n"),
    io:format("  Plot score vs iteration per label to visualise convergence curves.~n~n"),

    Summary = learn_metrics:summary(),
    io:format("SUMMARY: ~p~n~n", [Summary]),

    io:format("~s~n", [sep()]),
    io:format("EXPERIMENT COMPLETE~n"),
    io:format("~s~n~n", [sep()]),

    {ok, Engine, BuildResults}.

%% ===========================================================================
%% Subsystem goals
%% ===========================================================================

subsystem_goals() ->
    [
        {<<"peer_discovery">>,
         <<"Design and implement an Erlang module for peer discovery in a "
           "P2P messaging system. Use a gossip protocol or DHT-based "
           "approach. Include the module skeleton with key functions: "
           "join_network/1, discover_peers/0, handle_peer_announcement/2. "
           "Explain the discovery algorithm chosen and why.">>},

        {<<"transport_layer">>,
         <<"Design and implement an Erlang/OTP transport layer for a P2P "
           "messaging system using gen_tcp or gen_udp. Include connection "
           "management (connect, disconnect, reconnect with backoff), "
           "and a gen_server-based connection pool. Show the module "
           "skeleton with supervisor integration.">>},

        {<<"message_protocol">>,
         <<"Design a binary wire protocol for peer-to-peer message exchange "
           "in Erlang. Define message types (handshake, ping/pong, data, "
           "ack), framing (length-prefixed), and serialization using term_to_binary "
           "or a custom format. Include encode/1 and decode/1 functions "
           "with proper error handling for malformed input.">>},

        {<<"encryption_layer">>,
         <<"Design end-to-end encryption for a P2P messaging system in Erlang "
           "using the crypto module. Cover key exchange (e.g. X25519/ECDH), "
           "message encryption (AES-GCM), and forward secrecy via key "
           "rotation. Show the module skeleton with encrypt/3 and decrypt/3.">>},

        {<<"nat_traversal">>,
         <<"Explain and design a NAT traversal strategy for a P2P system in "
           "Erlang. Cover STUN-based hole punching, relay fallback (TURN-like), "
           "and how a peer detects its NAT type. Provide a high-level module "
           "design, not full implementation.">>}
    ].

%% ===========================================================================
%% Setup
%% ===========================================================================

setup(VllmUrl, Model, Mem0Url) ->
    [application:ensure_all_started(A)
     || A <- [crypto, ssl, inets, hackney, jiffy, learn]],

    learn_llm_cfg:set(#{
        chat_url => VllmUrl,
        api_key  => <<"none">>,
        model    => Model
    }),

    case whereis(learn_store) of
        undefined -> {ok, _} = learn_kstore:start_link();
        _         -> ok
    end,
    ok.

seed_eval_cases(Engine) ->
    Cases = [
        {<<"What protocol should peer discovery use?">>,
         <<"gossip protocol or Kademlia DHT">>},
        {<<"How should connections be retried on failure?">>,
         <<"exponential backoff">>},
        {<<"What encryption is recommended for forward secrecy?">>,
         <<"X25519 key exchange with key rotation">>},
        {<<"How does message framing prevent partial reads?">>,
         <<"length-prefixed framing">>}
    ],
    lists:foreach(fun({Q, A}) ->
        catch learn:eval_add(Engine, Q, #{expected_output => A})
    end, Cases).

%% ===========================================================================
%% Display helpers
%% ===========================================================================

print_architecture(#recursive_result{subtask_results = []}) ->
    io:format("(no subtask breakdown — single-shot architecture response)~n");
print_architecture(#recursive_result{subtask_results = Subs}) ->
    lists:foreach(fun(S) ->
        io:format("  • ~s~n", [clip(S#subtask_result.description, 80)])
    end, Subs).

print_trajectory(#convergent_result{iterations = Iters,
                                     stop_reason = Reason,
                                     final_score = Score}) ->
    lists:foreach(fun(I) ->
        Bar = bar(I#iteration.score, 20),
        io:format("  iter ~w │~s│ ~.2f  Δ~+.3f~n",
                  [I#iteration.n, Bar, I#iteration.score, I#iteration.delta])
    end, Iters),
    io:format("  → ~p, final score ~.2f~n", [Reason, Score]).

print_comparison(First, Second, Ms) ->
    F1 = First#convergent_result.final_score,
    F2 = Second#convergent_result.final_score,
    I1 = length(First#convergent_result.iterations),
    I2 = length(Second#convergent_result.iterations),
    io:format("  Before learning: score=~.2f  iterations=~w~n", [F1, I1]),
    io:format("  After learning:  score=~.2f  iterations=~w  (~wms)~n", [F2, I2, Ms]),
    ScoreDelta = F2 - F1,
    IterDelta  = I1 - I2,
    io:format("  Δ score: ~+.2f   Δ iterations saved: ~w~n", [ScoreDelta, IterDelta]),
    case {ScoreDelta > 0, IterDelta > 0} of
        {true, true}  -> io:format("  → Learning improved BOTH quality and speed.~n");
        {true, false} -> io:format("  → Learning improved quality.~n");
        {false, true} -> io:format("  → Learning improved convergence speed.~n");
        {false, false}-> io:format("  → No measurable improvement yet "
                                   "(try more traces or eval cases).~n")
    end.

bar(Score, Width) ->
    Filled = round(Score * Width),
    Empty  = max(0, Width - Filled),
    iolist_to_binary([
        binary:copy(<<"#">>, max(0, Filled)),
        binary:copy(<<".">>, Empty)
    ]).

sep() -> string:copies("=", 70).

clip(B, N) when is_binary(B), byte_size(B) =< N -> B;
clip(B, N) when is_binary(B) -> <<(binary:part(B, 0, N))/binary, "...">>;
clip(X, N) -> clip(iolist_to_binary(io_lib:format("~p", [X])), N).
