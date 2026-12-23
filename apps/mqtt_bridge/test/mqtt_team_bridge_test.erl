%%% mqtt_team_bridge_test.erl — a team's broker feeds only its own
%%% instances. The round trip needs a broker: EAGENT_TEST_MQTT=host:port
%%% (e.g. the stack's, 127.0.0.1:9102); without it that part is skipped.
-module(mqtt_team_bridge_test).
-include_lib("eunit/include/eunit.hrl").

topics_test() ->
    ?assertEqual(<<"factory/+/telemetry">>, mqtt_team_bridge:filter(<<"factory/{device}/telemetry">>)),
    ?assertEqual({ok, <<"vm-07">>}, mqtt_team_bridge:match(<<"factory/{device}/telemetry">>, <<"factory/vm-07/telemetry">>)),
    ?assertEqual({ok, <<"r2">>}, mqtt_team_bridge:match(<<"site/+/{device}/#">>, <<"site/a/r2/x/y">>)),
    ?assertEqual(nomatch, mqtt_team_bridge:match(<<"factory/{device}/telemetry">>, <<"factory/vm-07/status">>)),
    ?assertEqual(nomatch, mqtt_team_bridge:match(<<"factory/{device}/telemetry">>, <<"factory//telemetry">>)).

instance_test() ->
    ?assertEqual(<<"tu-vm-07">>, mqtt_team_bridge:instance(<<"tu-">>, <<"vm-07">>)),
    ?assertEqual(<<"tu-vm-07">>, mqtt_team_bridge:instance(<<"tu-">>, <<"tu-vm-07">>)),
    %% another team's id gets this team's prefix: it cannot reach it
    ?assertEqual(<<"tu-ex-pump">>, mqtt_team_bridge:instance(<<"tu-">>, <<"ex-pump">>)).

teams_test() ->
    os:putenv("EAGENT_MQTT_TEAMS", "[{\"team\":\"t\",\"prefix\":\"tu-\",\"host\":\"emqx\",\"topics\":[\"a/{device}\"]},"
                                   "{\"team\":\"bad\",\"prefix\":\"x-\",\"host\":\"h\",\"topics\":[\"no-device\"]}]"),
    try ?assertMatch([#{<<"team">> := <<"t">>}], mqtt_team_bridge:teams())
    after os:unsetenv("EAGENT_MQTT_TEAMS") end.

round_trip_test_() ->
    case os:getenv("EAGENT_TEST_MQTT") of
        false -> {"skipped: set EAGENT_TEST_MQTT=host:port", []};
        HP -> {setup, fun() -> setup(HP) end, fun cleanup/1,
               fun(St) -> [{timeout, 30, fun() -> round_trip(St) end}] end}
    end.

setup(HP) ->
    [H, P] = string:split(HP, ":"),
    Root = list_to_binary("eagenttest" ++ integer_to_list(erlang:unique_integer([positive]))),
    Cfg = #{<<"team">> => <<"t1">>, <<"prefix">> => <<"tu-">>, <<"host">> => list_to_binary(H),
            <<"port">> => list_to_integer(P),
            <<"topics">> => [<<Root/binary, "/{device}/metrics">>],
            <<"events_topic">> => <<Root/binary, "/events/{instance}">>},
    application:set_env(mqtt_bridge, teams, [Cfg]),
    {ok, _} = application:ensure_all_started(emqtt),
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/" ++ binary_to_list(Root)),
    os:putenv("AGENTS_METRICS_DIR", Dir),
    {ok, M} = device_metrics:start_link(), unlink(M),
    {ok, B} = mqtt_team_bridge:start_link(Cfg), unlink(B),
    {ok, C} = emqtt:start_link(#{host => H, port => list_to_integer(P), clientid => Root}),
    unlink(C),
    {ok, _} = emqtt:connect(C),
    #{m => M, b => B, c => C, root => Root, dir => Dir, host => H, port => list_to_integer(P)}.

cleanup(#{m := M, b := B, c := C, dir := Dir}) ->
    catch emqtt:disconnect(C),
    gen_server:stop(B), gen_server:stop(M),
    application:unset_env(mqtt_bridge, teams),
    os:unsetenv("AGENTS_METRICS_DIR"),
    file:del_dir_r(Dir).

round_trip(#{c := C, root := Root, host := H, port := Port}) ->
    %% this process receives what its own client is subscribed to
    {ok, Sub} = emqtt:start_link(#{host => H, port => Port, clientid => <<Root/binary, "-sub">>}),
    unlink(Sub),
    {ok, _} = emqtt:connect(Sub),
    {ok, _, _} = emqtt:subscribe(Sub, {<<Root/binary, "/events/#">>, 1}),
    wait(fun() -> lists:any(fun(#{connected := X}) -> X end, mqtt_team_bridge:status()) end),
    {ok, _} = emqtt:publish(C, <<Root/binary, "/vm-07/metrics">>, <<"{\"cabinet_temp_c\": 5.8}">>, 1),
    {ok, _} = emqtt:publish(C, <<Root/binary, "/vm-07/other">>, <<"{\"x\": 1}">>, 1),   %% not a metrics topic
    wait(fun() -> [M || #{metric := M} <- device_metrics:list_metrics(<<"tu-vm-07">>)] =:= [<<"cabinet_temp_c">>] end),
    %% events about the team's instances go to its broker; others' do not
    ok = mqtt_team_bridge:publish_event(#{id => <<"e1">>, type => <<"alert.opened">>, instance => <<"tu-vm-07">>,
                                          at => 1, data => #{}}),
    ok = mqtt_team_bridge:publish_event(#{id => <<"e2">>, type => <<"alert.opened">>, instance => <<"ex-pump">>,
                                          at => 1, data => #{}}),
    Topic = <<Root/binary, "/events/tu-vm-07">>,
    receive {publish, #{topic := Topic, payload := P}} -> #{<<"id">> := <<"e1">>} = json:decode(P)
    after 5000 -> error(no_event) end,
    receive {publish, #{payload := P2}} -> error({unexpected, P2}) after 500 -> ok end,
    emqtt:disconnect(Sub).

wait(F) -> wait(F, 100).
wait(_, 0) -> error(timeout);
wait(F, N) -> case F() of true -> ok; false -> timer:sleep(50), wait(F, N - 1) end.
