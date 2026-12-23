%% model_select_app.erl — starts model selection, local runtimes and cost
%% tracking (model_select_sup).
-module(model_select_app).
-behaviour(application).

-export([start/2, stop/1]).

start(_Type, _Args) -> model_select_sup:start_link().

stop(_State) -> ok.
