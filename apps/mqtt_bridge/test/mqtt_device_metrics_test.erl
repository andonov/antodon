%%% mqtt_device_metrics_test.erl — devices/<id>/metrics through the router
-module(mqtt_device_metrics_test).
-include_lib("eunit/include/eunit.hrl").

route_test_() ->
    {setup,
     fun() ->
         {ok, M} = device_metrics:start_link(), unlink(M),
         {ok, R} = mqtt_topic_router:start_link(), unlink(R),
         [M, R]
     end,
     fun(Pids) -> [gen_server:stop(P) || P <- Pids] end,
     fun() ->
         %% a recent time in seconds (samples older than 7 days are not kept)
         Ts = erlang:system_time(second) - 60,
         mqtt_topic_router:route(<<"devices/sensor-3/metrics">>,
                                 iolist_to_binary(["{\"ts\":", integer_to_list(Ts),
                                                   ",\"metrics\":{\"temp_c\":21.5,\"rh\":40}}"])),
         mqtt_topic_router:route(<<"devices/sensor-3/metrics">>, <<"not json">>),   %% logged, ignored
         wait_for(fun() -> device_metrics:list_metrics(<<"sensor-3">>) =/= [] end, 50),
         TsMs = Ts * 1000,
         ?assertMatch([#{metric := <<"rh">>, last_value := 40, last_ts := TsMs},
                       #{metric := <<"temp_c">>, last_value := 21.5}],
                      device_metrics:list_metrics(<<"sensor-3">>))
     end}.

wait_for(_, 0) -> ok;
wait_for(F, N) ->
    case F() of
        true  -> ok;
        false -> receive after 20 -> wait_for(F, N - 1) end
    end.
