%%% sandbox_app.erl
-module(sandbox_app).
-behaviour(application).
-export([start/2, stop/1]).

start(_Type, _Args) ->
    sandbox_sup:start_link().

stop(_State) -> ok.
