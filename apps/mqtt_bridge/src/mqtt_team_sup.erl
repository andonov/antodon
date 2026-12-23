%% mqtt_team_sup.erl — one mqtt_team_bridge per configured team broker
%% (EAGENT_MQTT_TEAMS); independent of the stack's own broker (MQTT_ENABLED).
-module(mqtt_team_sup).
-behaviour(supervisor).

-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    Children = [#{id => {team, T}, start => {mqtt_team_bridge, start_link, [Cfg]},
                  restart => permanent, shutdown => 5000, type => worker, modules => [mqtt_team_bridge]}
                || #{<<"team">> := T} = Cfg <- mqtt_team_bridge:teams()],
    {ok, {#{strategy => one_for_one, intensity => 10, period => 60}, Children}}.
