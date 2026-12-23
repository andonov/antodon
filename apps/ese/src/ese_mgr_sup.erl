%% ese_mgr_sup.erl
%% One partition's managers: a simple_one_for_one supervisor of ese_mgr,
%% partitioned by a hash of the manager's id like the satellites, so no single
%% supervisor holds all managers.
-module(ese_mgr_sup).
-behaviour(supervisor).

-export([start_link/1, start_mgr/1, name/1]).
-export([init/1]).

start_link(N) -> supervisor:start_link({local, name(N)}, ?MODULE, []).

start_mgr(#{id := Id} = Spec) -> supervisor:start_child(name(ese:partition(Id)), [Spec]).

name(N) -> list_to_atom("ese_mgrs_" ++ integer_to_list(N)).

init([]) ->
    {ok, {#{strategy => simple_one_for_one, intensity => 5, period => 60},
          [#{id => ese_mgr, start => {ese_mgr, start_link, []},
             restart => permanent, shutdown => 1000, type => worker}]}}.
