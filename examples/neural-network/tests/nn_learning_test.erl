%%% Card 4: learning, by backpropagation; the network learns XOR.
-module(nn_learning_test).
-include_lib("eunit/include/eunit.hrl").
-define(close(A, B), ?assert(abs((A) - (B)) < 1.0e-6)).

xor_samples() -> [{[0, 0], [0]}, {[0, 1], [1]}, {[1, 0], [1]}, {[1, 1], [0]}].
init() -> [[{[0.5, -0.4], 0.1}, {[-0.3, 0.8], -0.2}, {[0.7, 0.6], 0.0}, {[-0.6, -0.5], 0.3}],
           [{[0.4, -0.7, 0.5, -0.3], 0.1}]].

deltas_test() ->
    Net = [[{[1.0, 1.0], -1.5}, {[1.0, 1.0], -0.5}], [{[-2.0, 2.0], -0.5}]],
    [[H1, H2], [O1]] = nn:deltas(Net, tl(nn:outputs(Net, [1, 0])), [1]),
    ?close(0.05904793415027331, H1), ?close(-0.059047934150273304, H2), ?close(-0.12563191788991807, O1).

update_layer_test() ->
    [{[W1, W2], B}] = nn:update_layer([{[1.0, 2.0], 0.5}], [0.1], [1, 0], 0.5),
    ?close(0.95, W1), ?close(2.0, W2), ?close(0.45, B).

train_step_test() ->
    One = [{[1, 0], [1]}],
    ?assert(nn:loss(nn:train_step(init(), [1, 0], [1], 0.5), One) < nn:loss(init(), One)).

no_epochs_test() ->
    ?assertEqual(init(), nn:train(init(), xor_samples(), 0.5, 0)).

learns_xor_test() ->
    Trained = nn:train(init(), xor_samples(), 0.5, 10000),
    ?assert(nn:loss(Trained, xor_samples()) < 0.01),
    ?assertEqual([0, 1, 1, 0], [round(hd(nn:forward(Trained, I))) || {I, _} <- xor_samples()]).
