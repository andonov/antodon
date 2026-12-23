%%% eagent_learning_report_test.erl — the learning report's schedule and findings
-module(eagent_learning_report_test).
-include_lib("eunit/include/eunit.hrl").

%% 2026-10-26 is a Monday
ms_until_test() ->
    ?assertEqual(60 * 60_000, eagent_learning_report:ms_until({1, 7, 0}, {{2026, 10, 26}, {6, 0, 0}})),
    ?assertEqual(7 * 86_400_000, eagent_learning_report:ms_until({1, 7, 0}, {{2026, 10, 26}, {7, 0, 0}})),
    ?assertEqual(5 * 86_400_000 + 23 * 3_600_000, eagent_learning_report:ms_until({1, 7, 0}, {{2026, 10, 27}, {8, 0, 0}})),
    ?assertEqual(86_400_000, eagent_learning_report:ms_until({7, 7, 0}, {{2026, 10, 31}, {7, 0, 0}})).

findings_test() ->
    Base = #{requests => #{runs => 12, fast => 2, deep => 10},
             repeats => #{requests => 5, fast => 2},
             fast_outcomes => #{failure => 0},
             procedures => #{learned => 3, trusted => 1, retired => 0},
             golden => [#{instance => <<"a">>, passed => 3, total => 3}],
             rules => #{lift => #{significant => false, lift => 0.0, control_count => 1, treatment_count => 9}}},
    F = eagent_learning_report:findings(Base),
    ?assertEqual(<<"12 request(s): 2 answered without the model, 10 by the model">>, hd(F)),
    ?assert(lists:member(<<"learned rules: effect not measured yet (9 run(s) with rules, 1 control run(s))">>, F)),
    %% problems come first
    Bad = eagent_learning_report:findings(Base#{fast_outcomes := #{failure => 2},
                                                golden := [#{instance => <<"a">>, passed => 2, total => 3}],
                                                repeats := #{requests => 4, fast => 0}}),
    ?assertMatch([<<"2 answer(s) without the model were judged wrong", _/binary>>,
                  <<"golden sets failing on a">>,
                  <<"4 repeated request(s), none answered without the model">> | _], Bad),
    %% nothing asked: said plainly
    Quiet = eagent_learning_report:findings(Base#{requests := #{runs => 0, fast => 0, deep => 0},
                                                  repeats := #{requests => 0, fast => 0}, rules := null}),
    ?assert(lists:member(<<"no requests from people or services in this window: nothing to learn from">>, Quiet)),
    ?assert(lists:member(<<"learned rules: learn is not running">>, Quiet)).

repeats_test() ->
    R = fun(Ts, I, K, P) -> #{ts => Ts, instance => I, request_key => K, path => P} end,
    Rows = [R(3, <<"a">>, <<"k1">>, deep), R(1, <<"a">>, <<"k1">>, deep), R(2, <<"b">>, <<"k1">>, deep),
            R(4, <<"a">>, <<"k2">>, fast), R(5, <<"a">>, null, fast), R(6, <<"a">>, null, deep)],
    %% k1 again on a (ts 3), and both answers from procedures
    ?assertEqual([3, 4, 5], lists:sort([Ts || #{ts := Ts} <- eagent_learning_report:repeats(Rows)])).
