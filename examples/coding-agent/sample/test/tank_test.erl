-module(tank_test).
-include_lib("eunit/include/eunit.hrl").

fill_time_test() ->
    ?assertEqual(10.0, tank:fill_time(1000, 100)),
    ?assertError(function_clause, tank:fill_time(1000, 0)).

level_percent_test() ->
    ?assertEqual(50.0, tank:level_percent(500, 1000)),
    ?assertEqual(100.0, tank:level_percent(1500, 1000)).
