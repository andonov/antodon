%% web_app.erl — eagent's HTTP/WebSocket API, dashboard and pages, on one
%% listener (web_sup, nova_frontend_sup, eagent_router).
-module(web_app).
-behaviour(application).
-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    web_sup:start_link().

stop(_State) ->
    ok.
