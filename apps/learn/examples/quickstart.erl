%% examples/quickstart.erl
%%
%% Erlang/OTP port of the Python quickstart:
%%
%%   from agentlearn import Engine
%%   engine = Engine(model="gpt-4o-mini")
%%
%%   @engine.trace
%%   def my_agent(task: str) -> str:
%%       ...
%%
%% Run from the project root:
%%   rebar3 shell
%%   > c("examples/quickstart.erl").
%%   > quickstart:run().

-module(quickstart).
-include("learn.hrl").
-export([run/0, my_agent/2]).

run() ->
    %% ---------------------------------------------------------------
    %% 1. Start the engine
    %% ---------------------------------------------------------------
    {ok, Engine} = learn:start(#engine_config{
        model             = <<"gpt-4o-mini">>,
        injection_enabled = true
    }),

    %% ---------------------------------------------------------------
    %% 2. Wrap your agent with trace/2 (replaces @engine.trace)
    %%
    %%    The wrapper returns a new fun/1 that, when called:
    %%      a) fetches relevant knowledge (if injection_enabled)
    %%      b) runs my_agent/2 with (TaskInput, Knowledge)
    %%      c) evaluates the result via the configured signal
    %%      d) persists the trace to SQLite
    %% ---------------------------------------------------------------
    TracedAgent = learn:trace(Engine, fun my_agent/2, #{auto_inject => true}),

    %% ---------------------------------------------------------------
    %% 3. Run a few tasks (produces traces)
    %% ---------------------------------------------------------------
    Tasks = [
        <<"What is compound interest and how do I calculate it?">>,
        <<"Explain the difference between stocks and bonds">>,
        <<"How do I build an emergency fund?">>
    ],
    Results = [TracedAgent(Task) || Task <- Tasks],
    io:format("Agent results:~n"),
    lists:foreach(fun(R) -> io:format("  ~s~n~n", [R]) end, Results),

    %% ---------------------------------------------------------------
    %% 4. Add some eval cases
    %% ---------------------------------------------------------------
    learn:eval_add(Engine, <<"What is inflation?">>,
                        #{expected_output => <<"general price increase">>}),
    learn:eval_add(Engine, <<"What is a mutual fund?">>,
                        #{expected_output => <<"pooled investment vehicle">>}),

    %% ---------------------------------------------------------------
    %% 5. Run a learning cycle
    %% ---------------------------------------------------------------
    io:format("~nRunning learning cycle...~n"),
    Report = learn:learn(Engine),
    io:format("Learning report:~n"
              "  Traces analyzed:      ~w~n"
              "  Candidates generated: ~w~n"
              "  Candidates promoted:  ~w~n"
              "  Cost: $~.4f~n",
              [Report#learning_report.traces_analyzed,
               Report#learning_report.candidates_generated,
               Report#learning_report.candidates_promoted,
               Report#learning_report.total_cost_usd]),

    %% ---------------------------------------------------------------
    %% 6. Check status
    %% ---------------------------------------------------------------
    Status = learn:status(Engine),
    io:format("~nEngine status:~n"
              "  Active knowledge:  ~w items~n"
              "  Total traces:      ~w~n"
              "  Success rate:      ~s~n",
              [Status#engine_status.knowledge_active,
               Status#engine_status.traces_total,
               format_pct(Status#engine_status.current_accuracy)]),

    %% ---------------------------------------------------------------
    %% 7. Evaluate improvement
    %% ---------------------------------------------------------------
    io:format("~nInjection lift analysis:~n"),
    Lift = learn:injection_lift(Engine),
    io:format("  Treatment avg: ~.3f | Control avg: ~.3f | Lift: ~.3f~n"
              "  ~s~n",
              [Lift#lift_report.treatment_avg,
               Lift#lift_report.control_avg,
               Lift#lift_report.lift,
               Lift#lift_report.recommendation]),

    learn:stop(Engine),
    ok.

%% ---------------------------------------------------------------
%% The actual agent function (auto_inject=true passes knowledge as 2nd arg)
%% ---------------------------------------------------------------
my_agent(TaskInput, Knowledge) ->
    SystemPrompt = case Knowledge of
        <<>> ->
            <<"You are a helpful financial advisor. Be concise and accurate.">>;
        K    ->
            iolist_to_binary([
                "You are a helpful financial advisor. Be concise and accurate.\n\n",
                K
            ])
    end,
    case learn_llm:chat(<<"gpt-4o-mini">>, SystemPrompt, TaskInput) of
        {ok, Response} -> Response;
        {error, _}     -> <<"Sorry, I could not process your request.">>
    end.

%% ---------------------------------------------------------------
%% Helpers
%% ---------------------------------------------------------------
format_pct(undefined) -> <<"N/A">>;
format_pct(F) -> iolist_to_binary(io_lib:format("~.1f%", [F * 100])).
