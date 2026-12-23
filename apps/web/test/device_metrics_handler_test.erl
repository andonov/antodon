%%% device_metrics_handler_test.erl — /api/devices over real HTTP
-module(device_metrics_handler_test).
-include_lib("eunit/include/eunit.hrl").

-define(L, device_metrics_handler_test_listener).

http_test_() ->
    {setup,
     fun() ->
         {ok, _} = application:ensure_all_started(inets),
         {ok, _} = application:ensure_all_started(cowboy),
         {ok, M} = device_metrics:start_link(), unlink(M),
         Routes = [{"/api/devices", device_metrics_handler, []},
                   {"/api/devices/:device/metrics", device_metrics_handler, []}],
         {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                      #{env => #{dispatch => cowboy_router:compile([{'_', Routes}])}}),
         M
     end,
     fun(M) -> cowboy:stop_listener(?L), gen_server:stop(M) end,
     [fun post_and_list/0, fun metric_detail/0, fun errors/0]}.

post_and_list() ->
    {200, #{<<"stored">> := 2, <<"rejected">> := []}} =
        post("/api/devices/plc-7/metrics", <<"{\"metrics\":{\"cycle_ms\":12.5,\"errors\":0}}">>),
    {200, #{<<"stored">> := 1}} = post("/api/devices/plc-7/metrics", <<"{\"cycle_ms\":14.5}">>),
    {200, #{<<"devices">> := [#{<<"device">> := <<"plc-7">>, <<"samples">> := 3}]}} = http_get("/api/devices"),
    {200, #{<<"metrics">> := Ms}} = http_get("/api/devices/plc-7/metrics"),
    ?assertEqual([<<"cycle_ms">>, <<"errors">>], [maps:get(<<"metric">>, M) || M <- Ms]).

metric_detail() ->
    {200, #{<<"summary">> := S, <<"samples">> := Samples}} =
        http_get("/api/devices/plc-7/metrics?metric=cycle_ms&window_minutes=5"),
    ?assertMatch(#{<<"count">> := 2, <<"mean">> := 13.5, <<"last">> := 14.5}, S),
    ?assertEqual([12.5, 14.5], [maps:get(<<"value">>, X) || X <- Samples]).

errors() ->
    {404, #{<<"error">> := <<"unknown device">>}} = http_get("/api/devices/nope/metrics"),
    {404, #{<<"error">> := <<"no samples in window">>}} = http_get("/api/devices/plc-7/metrics?metric=rpm"),
    {400, #{<<"error">> := <<"invalid_json">>}} = post("/api/devices/plc-7/metrics", <<"{bad">>),
    {400, #{<<"error">> := <<"invalid_device_id">>}} = post("/api/devices/bad%20id/metrics", <<"{\"x\":1}">>).

http_get(Path) -> request(get, {url(Path), []}).
post(Path, Body) -> request(post, {url(Path), [], "application/json", Body}).

request(Method, Req) ->
    {ok, {{_, Status, _}, _, Body}} = httpc:request(Method, Req, [], [{body_format, binary}]),
    {Status, jsx:decode(Body, [return_maps])}.

url(Path) -> "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ Path.
