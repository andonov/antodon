%% examples/myapp/src/myapp_sup.erl
%%
%% Example application supervisor showing learn_worker
%% alongside your existing application children.

-module(myapp_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    AgentLearnSpec = #{
        id      => learn_worker,
        start   => {learn_worker, start_link, [#{
            vllm_url            => os:getenv("VLLM_BASE_URL", "http://localhost:8000/v1"),
            model               => os:getenv("LLM_MODEL",
                                             "meta-llama/Llama-3.1-8B-Instruct"),
            embed_url           => os:getenv("EMBEDDING_BASE_URL",
                                             "http://localhost:8001/v1"),
            store_path          => "./knowledge",
            learn_every_minutes => 30,
            learn_after_traces  => 50,
            control_percentage  => 0.1   %% 10% runs skip injection for A/B
        }]},
        restart => permanent,
        shutdown=> 5000,
        type    => worker,
        modules => [learn_worker]
    },
    {ok, {
        #{strategy => one_for_one, intensity => 3, period => 60},
        [AgentLearnSpec
         %% ... your other children
        ]
    }}.
