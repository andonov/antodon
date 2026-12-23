-module(stem_agent_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    SupFlags = #{
        strategy  => one_for_one,
        intensity => 5,
        period    => 10
    },

    %% What eagent uses of STEM: the phase-status tracker (eagent_pipeline
    %% reports each run's phases) and the tools' circuit breaker. STEM's own
    %% singleton agent, demo skills, memory and MCP manager are not started.
    Children = [
        #{id => stem_status_tracker,
          start => {stem_status_tracker, start_link, []},
          restart => permanent, type => worker},

        #{id => stem_cb_sup, start => {stem_cb_sup, start_link, []},
          restart => permanent, type => supervisor}
    ],

    {ok, {SupFlags, Children}}.
