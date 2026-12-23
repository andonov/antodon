%% tools_app.erl — tools for eagent instances (MCP servers).
-module(tools_app).
-behaviour(application).
-export([start/2, stop/1]).

start(_Type, _Args) -> tools_sup:start_link().
stop(_State) -> ok.
