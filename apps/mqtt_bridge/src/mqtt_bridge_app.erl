%%% mqtt_bridge_app.erl
%%% Application entry point for the MQTT bridge.
%%%
%%% Reads EMQX connection settings from sys.config (or environment
%%% variable overrides) and starts the supervision tree.
%%%
%%% Environment variable overrides (all optional):
%%%   MQTT_HOST        - broker hostname     (default: localhost)
%%%   MQTT_PORT        - broker port         (default: 1883)
%%%   MQTT_USERNAME    - SASL username       (default: "")
%%%   MQTT_PASSWORD    - SASL password       (default: "")
%%%   MQTT_CLIENTID    - client identifier   (default: agents-erl-bridge)
%%%   MQTT_SSL         - true | false        (default: false)
%%%   MQTT_ENABLED     - true | false        (default: true)
-module(mqtt_bridge_app).
-behaviour(application).

-export([start/2, stop/1]).

start(_Type, _Args) ->
    %% Apply env-var overrides before starting children
    apply_env_overrides(),
    Enabled = application:get_env(mqtt_bridge, enabled, true),
    case Enabled of
        false ->
            logger:info("[mqtt_bridge] disabled - skipping MQTT connection"),
            mqtt_bridge_sup:start_link();
        true ->
            Host = application:get_env(mqtt_bridge, host, "localhost"),
            Port = application:get_env(mqtt_bridge, port, 1883),
            logger:info("[mqtt_bridge] Starting - broker ~s:~p", [Host, Port]),
            mqtt_bridge_sup:start_link()
    end.

stop(_State) ->
    logger:info("[mqtt_bridge] Stopping"),
    ok.

%% -- Private --------------------------------------------------------------

apply_env_overrides() ->
    Overrides = [
        {"MQTT_HOST",     host,        fun(V) -> V end},
        {"MQTT_PORT",     port,        fun(V) -> list_to_integer(V) end},
        {"MQTT_USERNAME", username,    fun(V) -> V end},
        {"MQTT_PASSWORD", password,    fun(V) -> V end},
        {"MQTT_CLIENTID", clientid,    fun(V) -> V end},
        {"MQTT_SSL",      ssl,         fun("true") -> true; (_) -> false end},
        {"MQTT_ENABLED",  enabled,     fun("true") -> true; (_) -> false end}
    ],
    lists:foreach(fun({Env, Key, Parse}) ->
        case os:getenv(Env) of
            false -> ok;
            Val   ->
                try
                    application:set_env(mqtt_bridge, Key, Parse(Val))
                catch _:_ ->
                    logger:warning("[mqtt_bridge] Bad value for ~s: ~s", [Env, Val])
                end
        end
    end, Overrides).
