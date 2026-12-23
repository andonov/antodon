%% tank.erl: arithmetic for a water tank (the coding-agent example's project).
-module(tank).
-export([fill_time/2, level_percent/2]).

%% Minutes to fill Volume (litres) at Flow (litres per minute).
-spec fill_time(number(), number()) -> float().
fill_time(Volume, Flow) when Flow > 0, Volume >= 0 ->
    Volume / Flow.

%% The level in percent of Capacity (both litres), 0 to 100.
-spec level_percent(number(), number()) -> float().
level_percent(Litres, Capacity) when Capacity > 0 ->
    min(100.0, max(0.0, 100 * Litres / Capacity)).
