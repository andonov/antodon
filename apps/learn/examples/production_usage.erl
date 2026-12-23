%% examples/production_usage.erl
%%
%% How to use learn_worker in a real Erlang application.
%% This is the pattern you actually use — not the manual shell workflow.

-module(production_usage).
-include("learn.hrl").
-export([
    start/0,
    handle_user_request/1,
    add_known_eval/2,
    watch_learning/0,
    stop/0
]).

%% ---------------------------------------------------------------------------
%% start/0
%%
%% Called once at application startup (or from your supervisor).
%% learn_worker starts the engine, restores episodic memory,
%% and sets up the periodic learn timer automatically.
%% ---------------------------------------------------------------------------

start() ->
    {ok, _Pid} = learn_worker:start_link(#{
        vllm_url            => <<"http://localhost:8000/v1">>,
        model               => <<"meta-llama/Llama-3.1-8B-Instruct">>,
        embed_url           => <<"http://localhost:8001/v1">>,
        store_path          => <<"./knowledge">>,

        %% Learn automatically every 30 minutes or every 50 tasks
        learn_every_minutes => 30,
        learn_after_traces  => 50,

        %% 10% of runs skip injection — needed to measure lift via A/B
        control_percentage  => 0.1
    }),
    ok.

%% ---------------------------------------------------------------------------
%% handle_user_request/1
%%
%% Your main application entry point. Replaces whatever you were calling
%% before — the API is identical from the caller's perspective.
%% ---------------------------------------------------------------------------

-spec handle_user_request(binary()) -> binary().
handle_user_request(UserMessage) ->
    %% That's it. Tracing, knowledge injection, outcome scoring,
    %% effectiveness tracking — all happen transparently.
    learn_worker:run(learn_worker, UserMessage).

%% ---------------------------------------------------------------------------
%% add_known_eval/2
%%
%% Call this when you know the right answer for a type of question.
%% Builds the eval set that the statistical validator uses.
%% The more eval cases you have, the better validation quality.
%% ---------------------------------------------------------------------------

add_known_eval(Question, ExpectedAnswer) ->
    %% Get the engine pid from the worker
    Status = learn_worker:status(learn_worker),
    _ = Status,   %% just to confirm worker is alive
    Engine = get_engine_from_worker(learn_worker),
    learn:eval_add(Engine, Question, #{expected_output => ExpectedAnswer}).

%% ---------------------------------------------------------------------------
%% watch_learning/0
%%
%% Subscribe to learning events in your monitoring process.
%% ---------------------------------------------------------------------------

watch_learning() ->
    learn_worker:subscribe(learn_worker),
    watch_loop().

watch_loop() ->
    receive
        {learn_event, #{type := learn_complete,
                             promoted   := Promoted,
                             deprecated := Deprecated,
                             analyzed   := Analyzed,
                             duration_ms:= Ms}} ->
            io:format("[learning] cycle complete in ~wms~n"
                      "  Analyzed:   ~w traces~n"
                      "  Promoted:   ~w new rules~n"
                      "  Deprecated: ~w old rules~n",
                      [Ms, Analyzed, Promoted, Deprecated]),
            watch_loop()
    after 3_600_000 ->
        %% Unsubscribe if inactive for 1 hour
        learn_worker:unsubscribe(learn_worker)
    end.

%% ---------------------------------------------------------------------------
%% stop/0
%% ---------------------------------------------------------------------------

stop() ->
    gen_server:stop(learn_worker).

%% ---------------------------------------------------------------------------
%% Internal
%% ---------------------------------------------------------------------------

get_engine_from_worker(Worker) ->
    learn_worker:engine(Worker).
