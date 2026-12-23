%% tools_sup.erl — tools_mcp, which owns the MCP clients.
-module(tools_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    {ok, {#{strategy => one_for_one, intensity => 5, period => 60},
          [#{id => tools_mcp, start => {tools_mcp, start_link, []}, restart => permanent,
             shutdown => 5000, type => worker, modules => [tools_mcp]}]}}.
