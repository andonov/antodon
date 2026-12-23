-module(eagent_calc_test).
-include_lib("eunit/include/eunit.hrl").

ok(E) -> {ok, V} = eagent_calc:eval(E), V.

arithmetic_test() ->
    ?assertEqual(7, ok(<<"1 + 2 * 3">>)),
    ?assertEqual(9, ok(<<"(1 + 2) * 3">>)),
    ?assertEqual(-4, ok(<<"-(2 + 2)">>)),
    ?assertEqual(2.5, ok(<<"5 / 2">>)),
    ?assertEqual(3, ok(<<"6 / 2">>)),
    ?assertEqual(512, ok(<<"2 ^ 3 ^ 2">>)),
    ?assertEqual(0.3, ok(<<"0.1 + 0.2">>)),
    ?assertEqual(1500, ok(<<"1.5e3">>)),
    ?assertEqual(0.5, ok(<<".5">>)),
    ?assertEqual(30, ok(<<"200 * 15%">>)),
    ?assertEqual(29.52, ok(<<"round(6000 / 218 + 2, 2)">>)).

functions_test() ->
    ?assertEqual(1, ok(<<"min(3, 1, 2)">>)),
    ?assertEqual(3, ok(<<"MAX(3, 1, 2)">>)),
    ?assertEqual(6, ok(<<"sum(1, 2, 3)">>)),
    ?assertEqual(28, ok(<<"ceil(6000 / 218)">>)),
    ?assertEqual(27, ok(<<"floor(6000 / 218)">>)),
    ?assertEqual(3, ok(<<"abs(-3)">>)),
    ?assertEqual(4, ok(<<"sqrt(16)">>)),
    ?assertEqual(28, ok("round(27.5)")).

refused_test() ->
    [?assertMatch({error, _}, eagent_calc:eval(E))
     || E <- [<<"1 / 0">>, <<"1 +">>, <<"(1 + 2">>, <<"1 2">>, <<"os:cmd(\"ls\")">>,
              <<"x + 1">>, <<"foo(1)">>, <<"sqrt(-1)">>, <<"min()">>, <<"1e">>, <<".">>,
              binary:copy(<<"1+">>, 300), binary:copy(<<"(">>, 60) , 42]].

tool_test() ->
    ?assertEqual({ok, #{<<"expression">> => <<"2*21">>, <<"result">> => 42}},
                 agent_tools:predefined_executor(calculate, #{<<"expression">> => <<"2*21">>})),
    ?assertMatch({error, <<"calculate: ", _/binary>>},
                 agent_tools:predefined_executor(calculate, #{<<"expression">> => <<"1/0">>})).
