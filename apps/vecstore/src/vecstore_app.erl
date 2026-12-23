%% vecstore_app.erl
-module(vecstore_app).
-behaviour(application).
-export([start/2, stop/1]).

start(_Type, _Args) -> vecstore_sup:start_link().
stop(_State) -> ok.
