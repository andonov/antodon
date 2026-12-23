%%% mqtt_agent_bridge.erl
%%% Bidirectional bridge between the MQTT broker and the eagent node.
%%%
%%% Inbound: every message goes to mqtt_topic_router, which accepts only
%%% devices/<id>/metrics (device telemetry).
%%%
%%% Agents  MQTT (outbound):
%%%   agents-erl/<agent_id>/output       agent responses
%%%   agents-erl/system/events           system-level events
%%%   agents-erl/system/metrics          periodic metrics
%%%   agents-erl/stem/pipeline_events    STEM phase events
%%%
%%% WebSocket bridge:
%%%   All registered nova_mqtt_ws_handler PIDs receive every inbound
%%%   MQTT message so browser clients see real-time MQTT traffic.
-module(mqtt_agent_bridge).
-behaviour(gen_server).

-export([start_link/0, stop/0]).

%% Inbound - called by mqtt_client when a message arrives
-export([on_message/3]).

%% Outbound - called by agents / STEM to publish to MQTT
-export([publish_agent_event/3, publish_system_event/2,
         publish_metrics/1, publish_stem_event/2]).

%% WS registration - nova_mqtt_ws_handler registers here
-export([register_ws/1, unregister_ws/1]).

-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-define(SERVER, ?MODULE).
-define(WS_TAB, mqtt_bridge_ws_clients).

-record(state, {
    ws_clients :: ets:tid()
}).

%% -- Public API -----------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

stop() ->
    gen_server:stop(?SERVER).

%% Called by mqtt_client when a publish arrives from the broker.
-spec on_message(binary(), binary(), map()) -> ok.
on_message(Topic, Payload, Opts) ->
    gen_server:cast(?SERVER, {mqtt_in, Topic, Payload, Opts}).

%% Publish an agent response / event to MQTT.
-spec publish_agent_event(binary(), term(), map()) -> ok.
publish_agent_event(AgentId, Event, _Meta) ->
    Prefix = agent_event_prefix(),
    Topic  = <<Prefix/binary, "/", AgentId/binary, "/output">>,
    Payload = encode(Event),
    safe_publish(Topic, Payload, 1).

%% Publish a system-level event (health, errors, etc.)
-spec publish_system_event(binary(), map()) -> ok.
publish_system_event(EventType, Data) ->
    Prefix  = agent_event_prefix(),
    Topic   = <<Prefix/binary, "/system/events">>,
    Payload = encode(#{event => EventType, data => Data,
                       ts    => erlang:system_time(millisecond)}),
    safe_publish(Topic, Payload, 0).

%% Publish system metrics snapshot.
-spec publish_metrics(map()) -> ok.
publish_metrics(Metrics) ->
    Prefix  = agent_event_prefix(),
    Topic   = <<Prefix/binary, "/system/metrics">>,
    safe_publish(Topic, encode(Metrics), 0).

%% Publish a STEM pipeline event.
-spec publish_stem_event(binary(), map()) -> ok.
publish_stem_event(EventType, Data) ->
    Prefix  = agent_event_prefix(),
    Topic   = <<Prefix/binary, "/stem/pipeline_events">>,
    Payload = encode(#{type => EventType, data => Data,
                       ts   => erlang:system_time(millisecond)}),
    safe_publish(Topic, Payload, 0).

%% Register / unregister a nova_mqtt_ws_handler PID for push delivery.
-spec register_ws(pid()) -> ok.
register_ws(Pid) ->
    gen_server:cast(?SERVER, {register_ws, Pid}).

-spec unregister_ws(pid()) -> ok.
unregister_ws(Pid) ->
    gen_server:cast(?SERVER, {unregister_ws, Pid}).

%% -- gen_server callbacks -------------------------------------------------

init([]) ->
    Tab = ets:new(?WS_TAB, [named_table, public, set]),
    %% Subscribe to periodic metric publication every 30s
    erlang:send_after(30_000, self(), publish_metrics),
    {ok, #state{ws_clients = Tab}}.

handle_call(_Req, _From, State) ->
    {reply, ok, State}.

handle_cast({mqtt_in, Topic, Payload, _Opts}, State) ->
    %% 1. Push to all registered Nova WS clients
    push_to_ws_clients(Topic, Payload, State),
    %% 2. Route to agent system
    route_to_agents(Topic, Payload),
    {noreply, State};

handle_cast({register_ws, Pid}, #state{ws_clients = Tab} = State) ->
    ets:insert(Tab, {Pid, erlang:monitor(process, Pid)}),
    {noreply, State};

handle_cast({unregister_ws, Pid}, #state{ws_clients = Tab} = State) ->
    case ets:lookup(Tab, Pid) of
        [{Pid, Ref}] ->
            erlang:demonitor(Ref, [flush]),
            ets:delete(Tab, Pid);
        [] -> ok
    end,
    {noreply, State};

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({'DOWN', _Ref, process, Pid, _Reason},
            #state{ws_clients = Tab} = State) ->
    ets:delete(Tab, Pid),
    {noreply, State};

handle_info(publish_metrics, State) ->
    Total  = erlang:memory(total),
    Used   = erlang:memory(processes) + erlang:memory(system),
    Agents = try length(agent_registry:list_agents()) catch _:_ -> 0 end,
    publish_metrics(#{
        total_memory  => Total,
        used_memory   => Used,
        process_count => erlang:system_info(process_count),
        agent_count   => Agents,
        node          => erlang:atom_to_binary(node(), utf8),
        ts            => erlang:system_time(millisecond)
    }),
    erlang:send_after(30_000, self(), publish_metrics),
    {noreply, State};

handle_info(Info, State) ->
    logger:debug("[mqtt_agent_bridge] unhandled info: ~p", [Info]),
    {noreply, State}.

terminate(_Reason, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% -- Internal: inbound routing --------------------------------------------

route_to_agents(Topic, Payload) ->
    mqtt_topic_router:route(Topic, Payload).

push_to_ws_clients(Topic, Payload, #state{ws_clients = Tab}) ->
    %% Deliver as {mqtt_message, Topic, Payload} to each registered WS PID
    ets:foldl(fun({Pid, _Ref}, _) ->
        Pid ! {mqtt_message, Topic, Payload},
        ok
    end, ok, Tab).

%% -- Internal: outbound helpers -------------------------------------------

safe_publish(Topic, Payload, QoS) ->
    case whereis(mqtt_client) of
        undefined ->
            logger:debug("[mqtt_agent_bridge] mqtt_client not running, drop ~s", [Topic]);
        _ ->
            case catch mqtt_client:publish(Topic, Payload, QoS) of
                ok    -> ok;
                Error ->
                    logger:warning("[mqtt_agent_bridge] publish failed ~s: ~p",
                                   [Topic, Error])
            end
    end.

encode(Term) ->
    try thoas:encode(Term)
    catch _:_ ->
        list_to_binary(io_lib:format("~p", [Term]))
    end.

agent_event_prefix() ->
    Prefix = application:get_env(mqtt_bridge, agent_event_prefix, <<"agents-erl">>),
    case is_binary(Prefix) of
        true  -> Prefix;
        false -> list_to_binary(Prefix)
    end.
