%% examples/vllm_eagents_quickstart.erl
%%
%% Complete walkthrough: agentlearn + eagents + local vLLM
%%
%% ── Prerequisites ───────────────────────────────────────────────────────
%%
%% 1. Start your chat model (Llama, Mistral, Qwen, Phi, etc.):
%%
%%   vllm serve meta-llama/Llama-3.1-8B-Instruct \
%%       --port 8000 \
%%       --max-model-len 8192
%%
%% 2. Start an embedding model for semantic knowledge search (optional):
%%
%%   vllm serve BAAI/bge-m3 \
%%       --task embed \
%%       --port 8001 \
%%       --served-model-name text-embedding-3-small
%%
%%   The --served-model-name alias is required because eagents'
%%   vector_knowledge_store internally requests "text-embedding-3-small".
%%   If you skip this step, set embeddings_enabled => false in the config
%%   and agentlearn will fall back to SQLite FTS5 full-text search.
%%
%% 3. Build and start the shell:
%%
%%   cd agentlearn-erl
%%   rebar3 compile
%%   rebar3 shell
%%
%%   Then from the Erlang shell:
%%     c("examples/vllm_eagents_quickstart.erl"), vllm_eagents_quickstart:run().
%%
%% ────────────────────────────────────────────────────────────────────────

-module(vllm_eagents_quickstart).
-include("learn.hrl").
-export([run/0, run/1]).

-define(VLLM_CHAT_URL,  <<"http://localhost:8000/v1">>).
-define(VLLM_EMBED_URL, <<"http://localhost:8001/v1">>).
-define(MODEL,          <<"meta-llama/Llama-3.1-8B-Instruct">>).

run() ->
    run(#{}).

run(Opts) ->
    io:format("~n=== learn + eagent + local vLLM ===~n~n"),

    %% ── 1. Start eagents applications ────────────────────────────────────
    %%       (agents app starts openai_chat, vector_knowledge_store, etc.)
    io:format("[1] Starting eagents applications...~n"),
    ok = ensure_apps([crypto, ssl, inets, hackney, jiffy, esqlite,
                      models, vecstore, agents]),

    %% ── 2. Create an agent_instance using local vLLM ─────────────────────
    io:format("[2] Creating agent_instance...~n"),
    {ok, Agent} = agent_instance:start_link(#{
        name           => <<"support_agent">>,
        system_prompt  => <<"You are a helpful technical support assistant. "
                            "Give concise, accurate answers.">>,
        model          => ?MODEL,
        local_endpoint => #{
            base_url => ?VLLM_CHAT_URL,
            api_key  => <<"none">>
        }
    }),
    io:format("    agent_instance pid: ~p~n", [Agent]),

    %% ── 3. Start agentlearn engine ────────────────────────────────────────
    io:format("[3] Starting the learn engine...~n"),
    {ok, Engine} = learn_eagents_bridge:start(
        ?VLLM_CHAT_URL,
        ?MODEL,
        #{
            store_path        => <<"./knowledge">>,
            embedding_url     => ?VLLM_EMBED_URL,
            embedding_model   => <<"text-embedding-3-small">>,
            embeddings_enabled=> maps:get(embeddings_enabled, Opts, true),
            control_percentage=> 0.1    %% 10% of runs skip injection for A/B
        }
    ),

    %% ── 4. Register agent as the validation runner ────────────────────────
    %%       The statistical validator needs this to A/B test candidate fixes
    learn:set_agent_runner(Engine,
        learn_eagents_bridge:agent_runner(Agent)),

    %% ── 5. Wrap the agent with agentlearn tracing ─────────────────────────
    %%       TracedAgent :: fun(binary()) -> binary()
    %%       Every call creates a trace → SQLite and scores it via vllm_judge
    TracedAgent = learn_eagents_bridge:wrap_agent(Agent, Engine, #{
        inject_as => user_prefix    %% safe for concurrent calls
    }),
    io:format("[4] Agent wrapped with tracing.~n~n"),

    %% ── 6. Run some tasks ─────────────────────────────────────────────────
    io:format("[5] Running tasks (creating traces)...~n"),
    Tasks = [
        <<"How do I restart the nginx web server?">>,
        <<"What does the error 'connection refused' mean?">>,
        <<"How do I check which process is using port 8080?">>,
        <<"What is the difference between kill -9 and kill -15?">>,
        <<"How do I tail a log file in real time?">>
    ],
    lists:foreach(fun(Task) ->
        io:format("  Task: ~s~n", [Task]),
        try
            Result = TracedAgent(Task),
            io:format("  Reply: ~s~n~n", [clip(Result, 120)])
        catch E:R ->
            io:format("  Error: ~p:~p~n~n", [E, R])
        end
    end, Tasks),

    %% ── 7. Add evaluation cases ──────────────────────────────────────────
    io:format("[6] Adding evaluation cases...~n"),
    EvalCases = [
        {<<"How do I list running processes?">>,        <<"ps aux or top">>},
        {<<"How do I find a file by name in Linux?">>,  <<"find / -name filename">>},
        {<<"How do I copy a directory recursively?">>,  <<"cp -r source dest">>},
        {<<"How do I check available disk space?">>,    <<"df -h">>},
        {<<"How do I compress a directory to tar.gz?">>,<<"tar -czf archive.tar.gz dir">>}
    ],
    lists:foreach(fun({Task, Expected}) ->
        learn:eval_add(Engine, Task, #{expected_output => Expected})
    end, EvalCases),
    io:format("    Added ~w eval cases.~n~n", [length(EvalCases)]),

    %% ── 8. Learning cycle ─────────────────────────────────────────────────
    io:format("[7] Running learning cycle (analyze → validate → promote)...~n"),
    io:format("    This may take 1-3 minutes depending on your GPU.~n"),
    Report = learn_eagents_bridge:learn_and_broadcast(Engine, [Agent], #{
        max_fixes => 5
    }),
    io:format("~n    Learning report:~n"),
    io:format("      Traces analyzed:      ~w~n", [Report#learning_report.traces_analyzed]),
    io:format("      Candidates generated: ~w~n", [Report#learning_report.candidates_generated]),
    io:format("      Candidates promoted:  ~w~n", [Report#learning_report.candidates_promoted]),
    io:format("      Items deprecated:     ~w~n", [Report#learning_report.knowledge_deprecated]),

    %% ── 9. Inspect promoted knowledge ────────────────────────────────────
    ActiveItems = learn:knowledge_list(Engine, <<"active">>),
    io:format("~n[8] Active knowledge items (~w):~n", [length(ActiveItems)]),
    lists:foreach(fun(Item) ->
        io:format("    [~s] ~s~n      → ~s~n",
                  [Item#knowledge_item.fix_type,
                   clip(Item#knowledge_item.content, 80),
                   clip(Item#knowledge_item.applies_when, 60)])
    end, lists:sublist(ActiveItems, 5)),

    %% ── 10. Run tasks again — now with injected knowledge ─────────────────
    io:format("~n[9] Running tasks again with learned knowledge...~n"),
    lists:foreach(fun(Task) ->
        io:format("  Task: ~s~n", [Task]),
        try
            Result = TracedAgent(Task),
            io:format("  Reply: ~s~n~n", [clip(Result, 120)])
        catch E:R ->
            io:format("  Error: ~p:~p~n~n", [E, R])
        end
    end, lists:sublist(Tasks, 3)),

    %% ── 11. Status dashboard ─────────────────────────────────────────────
    Status = learn_eagents_bridge:status(Engine),
    io:format("[10] Engine status:~n"),
    io:format("     Active knowledge:  ~w items~n",  [Status#engine_status.knowledge_active]),
    io:format("     Total traces:      ~w~n",         [Status#engine_status.traces_total]),
    io:format("     Success rate:      ~s~n",          [fmt_pct(Status#engine_status.current_accuracy)]),
    io:format("     Improvement:       ~s~n",          [fmt_pct(Status#engine_status.improvement)]),

    %% ── 12. Injection lift (A/B test result) ─────────────────────────────
    Lift = learn:injection_lift(Engine),
    io:format("~n     A/B injection lift: ~.3f (treatment ~.2f vs control ~.2f)~n",
              [Lift#lift_report.lift,
               Lift#lift_report.treatment_avg,
               Lift#lift_report.control_avg]),
    io:format("     ~s~n~n", [Lift#lift_report.recommendation]),

    io:format("=== Done. Knowledge persisted to ./knowledge/agentlearn.db ===~n"),
    {ok, Engine, Agent}.

%% ---------------------------------------------------------------------------
%% Helpers
%% ---------------------------------------------------------------------------

ensure_apps([]) -> ok;
ensure_apps([App | Rest]) ->
    case application:ensure_started(App) of
        ok              -> ensure_apps(Rest);
        {error, {already_started, _}} -> ensure_apps(Rest);
        {error, Reason} ->
            io:format("  WARNING: could not start ~p: ~p~n", [App, Reason]),
            ensure_apps(Rest)
    end.

clip(B, N) when is_binary(B), byte_size(B) =< N -> B;
clip(B, N) when is_binary(B) -> <<(binary:part(B, 0, N))/binary, "...">>;
clip(B, N) -> clip(iolist_to_binary(io_lib:format("~p", [B])), N).

fmt_pct(undefined) -> <<"N/A">>;
fmt_pct(F) -> iolist_to_binary(io_lib:format("~.1f%", [F * 100])).
