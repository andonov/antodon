%% mqtt_team_bridge.erl — a team's own MQTT broker: its devices' telemetry
%% in, eagent's events about its instances out.
%%
%% One process per team in EAGENT_MQTT_TEAMS (JSON list) or the mqtt_bridge
%% `teams` setting:
%%   {"team": "techupgrade", "prefix": "tu-",
%%    "host": "emqx", "port": 1883, "tls": false,
%%    "username": "eagent", "password_env": "TU_MQTT_PASSWORD",
%%    "topics": ["factory/{device}/telemetry"],
%%    "events_topic": "factory/eagent/{instance}/events"}
%% A message on a topic matches a pattern; {device} names the instance:
%% the team's prefix is added when the device does not have it, so a team's
%% broker can only feed its own instances. The payload is the same JSON as
%% POST /api/v1/devices/:id/metrics. With events_topic, events about the
%% team's instances (eagent_events) are published there (QoS 1).
%% A lost connection is retried with back-off (2 s up to 5 min).
-module(mqtt_team_bridge).
-behaviour(gen_server).

-export([start_link/1, teams/0, publish_event/1, status/0]).
-export([filter/1, match/2, instance/2]).   %% pure, for tests
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(MAX_BACKOFF_MS, 300_000).

%% The configured teams (maps with binary keys), invalid ones left out.
-spec teams() -> [map()].
teams() ->
    Raw = case os:getenv("EAGENT_MQTT_TEAMS") of
        J when is_list(J), J =/= "" ->
            try json:decode(list_to_binary(J)) catch _:_ ->
                logger:warning("[mqtt_team] EAGENT_MQTT_TEAMS is not valid JSON"), []
            end;
        _ -> application:get_env(mqtt_bridge, teams, [])
    end,
    [T || T <- (case is_list(Raw) of true -> Raw; false -> [] end), valid(T)].

valid(#{<<"team">> := Team, <<"prefix">> := P, <<"host">> := H, <<"topics">> := [_ | _] = Ts})
  when is_binary(Team), is_binary(P), byte_size(P) > 0, is_binary(H) ->
    case lists:all(fun(T) -> is_binary(T) andalso binary:match(T, <<"{device}">>) =/= nomatch end, Ts) of
        true -> true;
        false -> logger:warning("[mqtt_team] ~s: every topic needs {device}", [Team]), false
    end;
valid(T) ->
    logger:warning("[mqtt_team] ignoring a team without team, prefix, host and topics: ~0p", [T]),
    false.

-spec start_link(map()) -> {ok, pid()} | {error, term()}.
start_link(#{<<"team">> := Team} = Cfg) ->
    gen_server:start_link({local, name(Team)}, ?MODULE, Cfg, []).

%% An event (eagent_events) to the teams whose prefix its instance has.
-spec publish_event(map()) -> ok.
publish_event(#{instance := Inst} = Event) ->
    [gen_server:cast(name(T), {event, Event})
     || #{<<"team">> := T, <<"prefix">> := P} = Cfg <- teams(), maps:is_key(<<"events_topic">>, Cfg),
        prefixed(Inst, P), whereis(name(T)) =/= undefined],
    ok.

-spec status() -> [map()].
status() ->
    [case catch gen_server:call(name(T), status, 2000) of
         #{} = S -> S;
         _ -> #{team => T, connected => false}
     end || #{<<"team">> := T} <- teams()].

%% -- pure ---------------------------------------------------------------------

%% A topic pattern as a subscription filter: {device} -> +.
-spec filter(binary()) -> binary().
filter(Pattern) -> binary:replace(Pattern, <<"{device}">>, <<"+">>, [global]).

%% The device a topic names under Pattern, or nomatch.
-spec match(binary(), binary()) -> {ok, binary()} | nomatch.
match(Pattern, Topic) ->
    Ps = binary:split(Pattern, <<"/">>, [global]),
    Ts = binary:split(Topic, <<"/">>, [global]),
    match_levels(Ps, Ts, undefined).

match_levels([], [], Dev) when is_binary(Dev) -> {ok, Dev};
match_levels([<<"#">>], _, Dev) when is_binary(Dev) -> {ok, Dev};
match_levels([<<"{device}">> | Ps], [D | Ts], _) when D =/= <<>> -> match_levels(Ps, Ts, D);
match_levels([<<"+">> | Ps], [_ | Ts], Dev) -> match_levels(Ps, Ts, Dev);
match_levels([P | Ps], [P | Ts], Dev) -> match_levels(Ps, Ts, Dev);
match_levels(_, _, _) -> nomatch.

%% The instance for a device of a team: the prefix is added unless there.
-spec instance(binary(), binary()) -> binary().
instance(Prefix, Device) ->
    case prefixed(Device, Prefix) of
        true -> Device;
        false -> <<Prefix/binary, Device/binary>>
    end.

%% -- gen_server -----------------------------------------------------------------

init(Cfg) ->
    process_flag(trap_exit, true),
    self() ! connect,
    {ok, #{cfg => Cfg, client => undefined, backoff => 2_000, received => 0, stored => 0, rejected => 0,
           connected_at => null, last_error => null}}.

handle_call(status, _From, #{cfg := #{<<"team">> := T, <<"host">> := H} = Cfg} = S) ->
    {reply, #{team => T, host => H, topics => maps:get(<<"topics">>, Cfg),
              connected => maps:get(client, S) =/= undefined, connected_at => maps:get(connected_at, S),
              received => maps:get(received, S), stored => maps:get(stored, S),
              rejected => maps:get(rejected, S), last_error => maps:get(last_error, S)}, S};
handle_call(_, _, S) -> {reply, {error, unknown_request}, S}.

handle_cast({event, Event}, #{client := C, cfg := #{<<"events_topic">> := Pattern}} = S) when C =/= undefined ->
    Topic = binary:replace(Pattern, <<"{instance}">>, maps:get(instance, Event), [global]),
    _ = catch emqtt:publish(C, Topic, iolist_to_binary(json:encode(Event)), 1),
    {noreply, S};
handle_cast(_, S) -> {noreply, S}.

handle_info(connect, #{cfg := Cfg, backoff := B} = S) ->
    case connect(Cfg) of
        {ok, C} ->
            logger:notice("[mqtt_team] ~s: connected to ~s", [maps:get(<<"team">>, Cfg), maps:get(<<"host">>, Cfg)]),
            {noreply, S#{client := C, backoff := 2_000, connected_at := erlang:system_time(millisecond), last_error := null}};
        {error, Why} ->
            logger:warning("[mqtt_team] ~s: cannot connect to ~s (~0p); again in ~b s",
                           [maps:get(<<"team">>, Cfg), maps:get(<<"host">>, Cfg), Why, B div 1000]),
            erlang:send_after(B, self(), connect),
            {noreply, S#{backoff := min(B * 2, ?MAX_BACKOFF_MS), last_error := fmt(Why)}}
    end;
handle_info({publish, #{topic := Topic, payload := Payload}}, #{cfg := Cfg} = S) ->
    {noreply, ingest(Cfg, Topic, Payload, S#{received := maps:get(received, S) + 1})};
handle_info({'EXIT', C, Why}, #{client := C, cfg := Cfg, backoff := B} = S) ->
    logger:warning("[mqtt_team] ~s: connection lost (~0p)", [maps:get(<<"team">>, Cfg), Why]),
    erlang:send_after(B, self(), connect),
    {noreply, S#{client := undefined, last_error := fmt(Why)}};
handle_info({disconnected, _, _}, S) ->
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

terminate(_, #{client := C}) when C =/= undefined -> catch emqtt:disconnect(C), ok;
terminate(_, _) -> ok.
code_change(_, S, _) -> {ok, S}.

%% -- internal ---------------------------------------------------------------------

connect(#{<<"team">> := Team, <<"host">> := Host} = Cfg) ->
    Password = case maps:get(<<"password_env">>, Cfg, undefined) of
        V when is_binary(V) -> list_to_binary(os:getenv(binary_to_list(V), ""));
        _ -> <<>>
    end,
    Opts = #{host => binary_to_list(Host), port => maps:get(<<"port">>, Cfg, 1883),
             clientid => <<"eagent-", Team/binary>>, clean_start => true, keepalive => 60,
             username => maps:get(<<"username">>, Cfg, <<>>), password => Password,
             ssl => maps:get(<<"tls">>, Cfg, false) =:= true},
    case outbound_policy:check_host(Host) of
        ok ->
            case emqtt:start_link(Opts) of
                {ok, C} ->
                    case emqtt:connect(C) of
                        {ok, _} ->
                            Qos = maps:get(<<"qos">>, Cfg, 1),
                            [emqtt:subscribe(C, {filter(T), Qos}) || T <- maps:get(<<"topics">>, Cfg)],
                            {ok, C};
                        {error, Why} -> catch emqtt:stop(C), {error, Why}
                    end;
                {error, Why} -> {error, Why}
            end;
        Err -> Err
    end.

ingest(#{<<"team">> := Team, <<"prefix">> := Prefix, <<"topics">> := Patterns}, Topic, Payload, S) ->
    Device = lists:foldl(fun(P, nomatch) -> match(P, Topic); (_, Found) -> Found end, nomatch, Patterns),
    Result = case Device of
        {ok, D} ->
            Inst = instance(Prefix, D),
            case device_metrics:valid_name(Inst) of
                true -> device_metrics:ingest_json(Inst, Payload);
                false -> {error, invalid_device}
            end;
        nomatch -> {error, unmatched_topic}
    end,
    Ok = element(1, Result) =:= ok,
    _ = catch eagent_metrics:inc(eagent_mqtt_messages_total, [{team, Team}, {stored, Ok}]),
    case Ok of
        true -> S#{stored := maps:get(stored, S) + 1};
        false ->
            logger:info("[mqtt_team] ~s: ~s not stored: ~0p", [Team, Topic, Result]),
            S#{rejected := maps:get(rejected, S) + 1}
    end.

name(Team) -> binary_to_atom(<<"mqtt_team_", Team/binary>>).

prefixed(I, P) -> byte_size(I) > byte_size(P) andalso binary:part(I, 0, byte_size(P)) =:= P.

fmt(T) -> iolist_to_binary(io_lib:format("~0P", [T, 6])).
