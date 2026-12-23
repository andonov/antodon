%% examples/stem_learn_quickstart.erl
%%
%% Complete example: agentlearn wired to the STEM 8-phase pipeline.
%%
%% What this demonstrates:
%%   • stem_agent:process/3 runs the full pipeline (Perceive→Adapt→
%%     SkillMatch→Reason→Plan→Execute→Learn→Respond)
%%   • agentlearn traces each run with rich phase data (intent, domain,
%%     reasoning strategy, execution success)
%%   • After learning, promoted knowledge is registered as STEM skills,
%%     so Phase 3 (SkillMatch) can short-circuit future similar tasks
%%   • STEM episodic memory is persisted to SQLite (survives restarts)
%%
%% Prerequisites:
%%   vllm serve meta-llama/Llama-3.1-8B-Instruct --port 8000
%%   (optional) vllm serve BAAI/bge-m3 --task embed --port 8001 \
%%              --served-model-name text-embedding-3-small
%%
%% Run:
%%   rebar3 shell
%%   c("examples/stem_learn_quickstart.erl").
%%   stem_learn_quickstart:run().

-module(stem_learn_quickstart).
-include("learn.hrl").
-include_lib("stem/include/stem_types.hrl").
-export([run/0, run/1]).

-define(VLLM_URL,   <<"http://localhost:8000/v1">>).
-define(EMBED_URL,  <<"http://localhost:8001/v1">>).
-define(MODEL,      <<"meta-llama/Llama-3.1-8B-Instruct">>).

run() -> run(#{}).

run(Opts) ->
    io:format("~n=== STEM + learn (local vLLM) ===~n~n"),

    %% ── 1. Start required applications ─────────────────────────────────
    io:format("[1] Starting applications...~n"),
    [ok = ensure_app(A) || A <- [crypto, ssl, inets, hackney, jiffy,
                                  esqlite, vecstore, models,
                                  agents, stem]],

    %% ── 2. Start agentlearn via STEM bridge ─────────────────────────────
    io:format("[2] Starting learn (STEM mode)...~n"),
    {ok, Engine} = learn_stem_bridge:start(
        ?VLLM_URL, ?MODEL,
        #{
            store_path        => <<"./knowledge">>,
            embedding_url     => ?EMBED_URL,
            embeddings_enabled=> maps:get(embeddings_enabled, Opts, true),
            control_percentage=> 0.1
        }
    ),

    %% ── 3. Restore episodic memory from SQLite ──────────────────────────
    io:format("[3] Replaying episodic memory from disk...~n"),
    StorePid = whereis(learn_store),
    learn_episodic_persistence:init(StorePid),

    %% ── 4. Register agentlearn as the validator runner ──────────────────
    io:format("[4] Wiring agent runner for A/B validation...~n"),
    learn:set_agent_runner(Engine, fun(Task, _KnowledgeIds) ->
        case stem_agent:process(learn_utils:new_id(),
                                #agent_message{role=user, content=Task, metadata=#{}},
                                undefined) of
            {ok, #agent_response{content = C}} -> C;
            _ -> <<>>
        end
    end),

    %% ── 5. Wrap stem_agent with agentlearn tracing ──────────────────────
    io:format("[5] Wrapping stem_agent with tracing...~n"),
    TracedAgent = learn_stem_bridge:wrap_stem_agent(Engine),

    %% ── 6. Run tasks — each goes through all 8 STEM phases ──────────────
    io:format("~n[6] Running tasks through the full STEM pipeline...~n~n"),
    Tasks = [
        <<"How do I configure nginx as a reverse proxy?">>,
        <<"What is the difference between erlang processes and OS threads?">>,
        <<"How do I implement a gen_server in Erlang OTP?">>,
        <<"Explain the CAP theorem in distributed systems">>,
        <<"How do I set up SSL certificates with Let's Encrypt?">>
    ],
    lists:foreach(fun(Task) ->
        io:format("  Task: ~s~n", [Task]),
        try
            Result = TracedAgent(Task),
            io:format("  Reply: ~s~n", [clip(Result, 100)]),
            %% Persist episode to SQLite (survives restart)
            Episode = #episode{
                id          = learn_utils:new_id(),
                task_id     = learn_utils:new_id(),
                timestamp   = erlang:system_time(second),
                message     = Task,
                response    = Result,
                intent      = <<>>,     %% filled by STEM's learn phase
                complexity  = simple,
                success     = true,
                duration_ms = 0
            },
            learn_episodic_persistence:persist(StorePid, Episode)
        catch E:R ->
            io:format("  Error: ~p:~p~n", [E, R])
        end,
        io:format("~n")
    end, Tasks),

    %% ── 7. Show STEM skill state before learning ─────────────────────────
    io:format("[7] STEM skills before learning:~n"),
    show_stem_skills(),

    %% ── 8. Add eval cases ────────────────────────────────────────────────
    io:format("~n[8] Adding evaluation cases...~n"),
    EvalCases = [
        {<<"How do I reload nginx config?">>,      <<"nginx -s reload">>},
        {<<"What is a gen_server callback?">>,     <<"handle_call handle_cast handle_info">>},
        {<<"How do I start a supervised process?">>,<<"supervisor:start_child">>},
        {<<"What is CAP consistency?">>,            <<"all nodes see same data simultaneously">>},
        {<<"How do I renew SSL certificates?">>,   <<"certbot renew">>}
    ],
    [learn:eval_add(Engine, T, #{expected_output => E}) || {T, E} <- EvalCases],
    io:format("    Added ~w eval cases.~n", [length(EvalCases)]),

    %% ── 9. Learning cycle ────────────────────────────────────────────────
    io:format("~n[9] Running learning cycle...~n"),
    io:format("    Analyzing failure traces → vLLM~n"),
    io:format("    Validating candidates via A/B test~n"),
    io:format("    Promoting winners to STEM skills~n~n"),
    Report = learn_stem_bridge:learn_and_broadcast(Engine, #{max_fixes => 5}),

    io:format("    Result:~n"),
    io:format("      Traces analyzed:  ~w~n", [Report#learning_report.traces_analyzed]),
    io:format("      Rules generated:  ~w~n", [Report#learning_report.candidates_generated]),
    io:format("      Rules promoted:   ~w~n", [Report#learning_report.candidates_promoted]),
    io:format("      Rules deprecated: ~w~n", [Report#learning_report.knowledge_deprecated]),

    %% ── 10. Show STEM skills after learning ──────────────────────────────
    io:format("~n[10] STEM skills after learning (learned items registered as skills):~n"),
    show_stem_skills(),

    %% ── 11. Run tasks again — STEM Phase 3 can now short-circuit ─────────
    io:format("~n[11] Re-running tasks — Phase 3 may short-circuit via STEM skill:~n~n"),
    lists:foreach(fun(Task) ->
        io:format("  Task: ~s~n", [Task]),
        try
            Result = TracedAgent(Task),
            io:format("  Reply: ~s~n~n", [clip(Result, 100)])
        catch E:R ->
            io:format("  Error: ~p:~p~n~n", [E, R])
        end
    end, lists:sublist(Tasks, 3)),

    %% ── 12. Final status ─────────────────────────────────────────────────
    S = learn_stem_bridge:status(Engine),
    io:format("[12] Final status:~n"),
    io:format("     Active knowledge:  ~w items~n", [S#engine_status.knowledge_active]),
    io:format("     Total traces:      ~w~n",        [S#engine_status.traces_total]),
    io:format("     Current accuracy:  ~s~n",         [pct(S#engine_status.current_accuracy)]),
    io:format("     Improvement:       ~s~n",         [pct(S#engine_status.improvement)]),
    io:format("~n=== Complete. Knowledge in ./knowledge/agentlearn.db ===~n"),
    {ok, Engine}.

%% ---------------------------------------------------------------------------
%% Helpers
%% ---------------------------------------------------------------------------

show_stem_skills() ->
    case whereis(stem_skill_mgr) of
        undefined ->
            io:format("    (stem_skill_mgr not running)~n");
        _ ->
            case stem_skill_mgr:list_skills() of
                {ok, Skills} ->
                    lists:foreach(fun(S) ->
                        io:format("    [~s] ~s  intent=~s  activations=~w~n",
                                  [S#skill.maturity, S#skill.name,
                                   S#skill.intent_pattern,
                                   S#skill.activation_count])
                    end, Skills);
                _ ->
                    io:format("    (could not list skills)~n")
            end
    end.

ensure_app(App) ->
    case application:ensure_started(App) of
        ok                            -> ok;
        {error, {already_started, _}} -> ok;
        {error, R} ->
            io:format("  WARNING: ~p: ~p~n", [App, R]), ok
    end.

clip(B, N) when is_binary(B), byte_size(B) =< N -> B;
clip(B, N) when is_binary(B) -> <<(binary:part(B, 0, N))/binary, "...">>;
clip(X, N) -> clip(iolist_to_binary(io_lib:format("~p", [X])), N).

pct(undefined) -> <<"N/A">>;
pct(F) -> iolist_to_binary(io_lib:format("~.1f%", [F * 100])).
