%% device_metrics_handler.erl
%%
%% HTTP access to device_metrics.
%%
%% POST /api/devices/:device/metrics
%%   {"ts": 1792104000000, "metrics": {"pressure_bar": 5.2}}  or  {"pressure_bar": 5.2}
%%   → {"stored": 1, "rejected": [...]}
%%
%% GET  /api/devices                         → devices with metric/sample counts
%% GET  /api/devices/:device/metrics         → the device's metrics
%% GET  /api/devices/:device/metrics?metric=pressure_bar[&window_minutes=60][&limit=100]
%%                                           → summary + samples for one metric
-module(device_metrics_handler).
-export([init/2]).

-define(MAX_BODY, 1024 * 1024).

init(Req0, State) ->
    Req = handle(cowboy_req:method(Req0), cowboy_req:binding(device, Req0), Req0),
    {ok, Req, State}.

handle(<<"GET">>, undefined, Req) ->
    reply(200, #{devices => device_metrics:list_devices()}, Req);

handle(<<"POST">>, Device, Req0) ->
    case cowboy_req:read_body(Req0, #{length => ?MAX_BODY}) of
        {more, _, Req1} ->
            reply(413, #{error => <<"payload too large">>}, Req1);
        {ok, Body, Req1} ->
            case device_metrics:ingest_json(Device, Body) of
                {ok, Result}     -> reply(200, Result, Req1);
                {error, Reason}  -> reply(400, #{error => fmt(Reason)}, Req1)
            end
    end;

handle(<<"GET">>, Device, Req) ->
    Qs = maps:from_list(cowboy_req:parse_qs(Req)),
    case device_metrics:list_metrics(Device) of
        [] ->
            reply(404, #{error => <<"unknown device">>, device => Device}, Req);
        Metrics ->
            case maps:get(<<"metric">>, Qs, undefined) of
                undefined ->
                    reply(200, #{device => Device, metrics => Metrics}, Req);
                Metric ->
                    WindowMs = int(maps:get(<<"window_minutes">>, Qs, <<"60">>), 60) * 60_000,
                    Limit = min(int(maps:get(<<"limit">>, Qs, <<"100">>), 100), 10_000),
                    case device_metrics:summary(Device, Metric, #{window_ms => WindowMs}) of
                        {ok, Stats} ->
                            Since = erlang:system_time(millisecond) - WindowMs,
                            Samples = device_metrics:recent(Device, Metric, #{since => Since, limit => Limit}),
                            reply(200, #{device => Device, metric => Metric, summary => Stats,
                                         samples => [#{ts => T, value => V} || {T, V} <- Samples]}, Req);
                        {error, no_data} ->
                            reply(404, #{error => <<"no samples in window">>, device => Device,
                                         metric => Metric}, Req)
                    end
            end
    end;

handle(_, _, Req) ->
    reply(405, #{error => <<"method not allowed">>}, Req).

int(B, Default) ->
    try binary_to_integer(B) of
        N when N > 0 -> N;
        _ -> Default
    catch _:_ -> Default
    end.

reply(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req).

fmt(T) when is_atom(T) -> atom_to_binary(T, utf8);
fmt(T) -> iolist_to_binary(io_lib:format("~p", [T])).
