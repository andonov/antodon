%% model_select_sup.erl — the processes eAgent's own model choice needs:
%% hardware detection, the local runtimes, the selection strategy, the
%% selector, and cost tracking. Until 0.7.0 under agent_sup and openai_sup.
-module(model_select_sup).
-behaviour(supervisor).

-export([start_link/0, init/1]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    Worker = fun(M) -> #{id => M, start => {M, start_link, []}, restart => permanent, shutdown => 5000,
                         type => worker, modules => [M]} end,
    {ok, {#{strategy => one_for_one, intensity => 10, period => 60},
          [Worker(M) || M <- [hardware_detector, local_runtime_manager, model_selection_strategy, llm_selector,
                              cost_tracker]]}}.
