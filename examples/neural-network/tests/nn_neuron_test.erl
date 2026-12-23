%%% Card 1: a neuron and a layer.
-module(nn_neuron_test).
-include_lib("eunit/include/eunit.hrl").
-define(close(A, B), ?assert(abs((A) - (B)) < 1.0e-6)).

sigmoid_test() ->
    ?close(0.5, nn:sigmoid(0)),
    ?close(0.8807970779778823, nn:sigmoid(2)),
    ?close(1 - nn:sigmoid(2), nn:sigmoid(-2)).

activate_test() ->
    ?close(nn:sigmoid(0.5), nn:activate({[1.0, 1.0], -1.5}, [1, 1])),
    ?close(0.5, nn:activate({[0.5, -1.0], 0.0}, [0, 0])).

layer_test() ->
    [A, B] = nn:layer([{[1.0], 0.0}, {[-1.0], 0.0}], [2]),
    ?close(nn:sigmoid(2), A),
    ?close(nn:sigmoid(-2), B).
