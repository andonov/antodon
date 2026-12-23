%% eagent_stats_handler.erl
%%
%% GET /api/eagents/stats?window=1h|24h|7d|30d&instance=<id>
%%   → the dashboard's figures (eagent_stats:summary/1): activity, answered
%%     locally vs through the model, answer times, learning speed, outcomes,
%%     per instance. Page: /eagents.
-module(eagent_stats_handler).
-export([init/2]).

-define(WINDOWS, [{<<"1h">>, 3_600_000}, {<<"24h">>, 86_400_000},
                  {<<"7d">>, 7 * 86_400_000}, {<<"30d">>, 30 * 86_400_000}]).

init(Req0, State) ->
    Req = case cowboy_req:method(Req0) of
        <<"GET">> ->
            Qs = cowboy_req:parse_qs(Req0),
            case lists:keyfind(proplists:get_value(<<"window">>, Qs, <<"24h">>), 1, ?WINDOWS) of
                {_, Ms} ->
                    Opts0 = #{window_ms => Ms},
                    %% one instance, else a client team's own (its dashboard)
                    Opts = case {proplists:get_value(<<"instance">>, Qs), nova_auth:client(Req0)} of
                        {I, _} when is_binary(I), I =/= <<>> -> Opts0#{instance => I};
                        {_, #{prefix := P}} -> Opts0#{instance => {prefix, P}};
                        _ -> Opts0
                    end,
                    %% with the metric store's series against its cap (device_metrics)
                    reply(200, (eagent_stats:summary(Opts))#{metric_series => catch_status()}, Req0);
                false ->
                    reply(400, #{error => <<"window: 1h, 24h, 7d or 30d">>}, Req0)
            end;
        _ ->
            reply(405, #{error => <<"method not allowed">>}, Req0)
    end,
    {ok, Req, State}.

reply(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>,
                               <<"cache-control">> => <<"no-store">>}, jsx:encode(Body), Req).

catch_status() ->
    case catch device_metrics:series_status() of
        M when is_map(M) -> M;
        _ -> null
    end.
