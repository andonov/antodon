%%% mqtt_bridge.hrl
%%% Shared macros and records for the mqtt_bridge application.

%% Default QoS levels
-define(MQTT_QOS_AT_MOST_ONCE,  0).
-define(MQTT_QOS_AT_LEAST_ONCE, 1).
-define(MQTT_QOS_EXACTLY_ONCE,  2).

%% Built-in topic patterns (input side)
-define(TOPIC_AGENT_INPUT,    <<"agents/+/input">>).
-define(TOPIC_BROADCAST,      <<"agents/broadcast">>).
-define(TOPIC_SYSTEM_COMMAND, <<"system/command">>).
-define(TOPIC_STEM_CHAT,      <<"stem/chat">>).

%% Logging helpers
-define(MQTT_LOG_INFO(Fmt, Args),
    logger:info("[mqtt_bridge] " ++ Fmt, Args)).
-define(MQTT_LOG_WARN(Fmt, Args),
    logger:warning("[mqtt_bridge] " ++ Fmt, Args)).
-define(MQTT_LOG_ERROR(Fmt, Args),
    logger:error("[mqtt_bridge] " ++ Fmt, Args)).
-define(MQTT_LOG_DEBUG(Fmt, Args),
    logger:debug("[mqtt_bridge] " ++ Fmt, Args)).
