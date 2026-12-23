%% metrics_handler.erl — GET /metrics: eagent's metrics in the Prometheus
%% text format (eagent_metrics). Needs the operator token or the read-only
%% AGENTS_METRICS_TOKEN (nova_auth), which opens this path only.
-module(metrics_handler).
-export([init/2]).

init(#{method := <<"GET">>} = Req0, State) ->
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"text/plain; version=0.0.4; charset=utf-8">>},
                           eagent_metrics:render(), Req0),
    {ok, Req, State};
init(Req0, State) ->
    Req = cowboy_req:reply(405, #{<<"content-type">> => <<"application/json">>},
                           <<"{\"error\":\"method not allowed\"}">>, Req0),
    {ok, Req, State}.
