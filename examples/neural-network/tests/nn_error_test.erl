%%% Card 3: how wrong it is, and the error terms.
-module(nn_error_test).
-include_lib("eunit/include/eunit.hrl").
-define(close(A, B), ?assert(abs((A) - (B)) < 1.0e-6)).

loss_test() ->
    ?close(0.25, nn:loss([[{[0.0], 0.0}]], [{[1], [1]}])).

outputs_test() ->
    Net = [[{[1.0, 1.0], -1.5}, {[1.0, 1.0], -0.5}], [{[-2.0, 2.0], -0.5}]],
    Acts = nn:outputs(Net, [1, 0]),
    ?assertEqual(3, length(Acts)),
    ?assertEqual([1, 0], hd(Acts)),
    ?assertEqual(nn:layer(hd(Net), [1, 0]), lists:nth(2, Acts)),
    ?assertEqual(nn:forward(Net, [1, 0]), lists:last(Acts)).

output_deltas_test() ->
    [D] = nn:output_deltas([0.5], [1]),
    ?close(-0.125, D).

hidden_deltas_test() ->
    [D1, D2] = nn:hidden_deltas([{[2.0, -1.0], 0.0}], [0.1], [0.5, 0.25]),
    ?close(0.05, D1),
    ?close(-0.01875, D2).
