%%% sandbox_sup.erl
-module(sandbox_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    {ok, {#{strategy => one_for_one, intensity => 3, period => 10},
          [#{id => sandbox_manager,
             start => {sandbox_manager, start_link, []},
             shutdown => 10000}]}}.
