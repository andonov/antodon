%%% mqtt_bridge_sup.erl
%%% Top-level supervisor for the MQTT bridge application.
%%%
%%% Supervision tree:
%%%
%%%   mqtt_bridge_sup  (one_for_one)
%%%     +- mqtt_topic_router   - ETS-based topic-to-handler dispatch table
%%%     +- mqtt_agent_bridge   - routes MQTT  agent system events
%%%     +- mqtt_client         - emqtt connection + auto-reconnect
%%%
%%% mqtt_client is started LAST so the routing layer is ready before
%%% messages can arrive.
-module(mqtt_bridge_sup).
-behaviour(supervisor).

-export([start_link/0, init/1]).

-define(SERVER, ?MODULE).

start_link() ->
    supervisor:start_link({local, ?SERVER}, ?MODULE, []).

init([]) ->
    SupFlags = #{
        strategy  => one_for_one,
        intensity => 0,
        period    => 30
    },

    TopicRouter = #{
        id       => mqtt_topic_router,
        start    => {mqtt_topic_router, start_link, []},
        restart  => permanent,
        shutdown => 5000,
        type     => worker,
        modules  => [mqtt_topic_router]
    },

    AgentBridge = #{
        id       => mqtt_agent_bridge,
        start    => {mqtt_agent_bridge, start_link, []},
        restart  => permanent,
        shutdown => 5000,
        type     => worker,
        modules  => [mqtt_agent_bridge]
    },

    %% Only start the MQTT client if the bridge is enabled
    Children =
        case application:get_env(mqtt_bridge, enabled, true) of
            false ->
                [TopicRouter, AgentBridge];
            true ->
                MqttClient = #{
                    id       => mqtt_client,
                    start    => {mqtt_client, start_link, []},
                    restart  => permanent,
                    shutdown => 10_000,
                    type     => worker,
                    modules  => [mqtt_client]
                },
                [TopicRouter, AgentBridge, MqttClient]
        end,

    %% teams' own brokers, whether or not the stack's broker is used
    TeamSup = #{id => mqtt_team_sup, start => {mqtt_team_sup, start_link, []},
                restart => permanent, shutdown => infinity, type => supervisor, modules => [mqtt_team_sup]},
    {ok, {SupFlags, Children ++ [TeamSup]}}.
