%% vecstore_sup.erl — one child per store (vecstore:create_store/1).
-module(vecstore_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    {ok, {#{strategy => simple_one_for_one, intensity => 10, period => 60},
          [#{id => vecstore, start => {vecstore, start_link, []}, restart => transient, shutdown => 10000}]}}.
