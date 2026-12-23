-module(stem_cb_sup).
-behaviour(supervisor).
-export([start_link/0, start_cb/1, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

%% Extra breakers can be added at runtime; `execution` always exists.
start_cb(Name) ->
    supervisor:start_child(?MODULE, cb_spec(Name)).

%% The execution breaker is a static child, so it is up before stem_agent
%% starts (stem_agent_sup starts children in order). It used to be started
%% 500 ms later from a spawned process, and requests in that window crashed.
init([]) ->
    SupFlags = #{
        strategy  => one_for_one,
        intensity => 10,
        period    => 60
    },
    {ok, {SupFlags, [cb_spec(execution)]}}.

cb_spec(Name) ->
    #{id      => {stem_circuit_breaker, Name},
      start   => {stem_circuit_breaker, start_link, [Name]},
      restart => transient,
      type    => worker}.
