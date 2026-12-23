%% ese_part_sup.erl
%% One partition's owners: a simple_one_for_one supervisor of ese_owner (for the domain's entities), with
%% the owners as temporary children. It never restarts an owner, so no owner
%% crash, and no burst of them, counts against its restart intensity or can end
%% it. The partition's keeper (ese_keeper) watches the owners and restarts
%% them from the store (REC-001, REC-002).
-module(ese_part_sup).
-behaviour(supervisor).

-export([start_link/1, name/1]).
-export([init/1]).

start_link(N) -> supervisor:start_link({local, name(N)}, ?MODULE, []).

name(N) -> list_to_atom("ese_part_" ++ integer_to_list(N)).

init([]) ->
    {ok, {#{strategy => simple_one_for_one, intensity => 5, period => 60},
          [#{id => ese_owner, start => {ese_owner, start_link, [ese_entity:module()]},
             restart => temporary, shutdown => 1000, type => worker}]}}.
