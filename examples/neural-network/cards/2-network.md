## What
The second step of the neural network in src/nn.erl, which already has sigmoid/1, activate/2 and layer/2. Add a
network made of layers, and its forward pass:

    new(Sizes, Seed) -> Network
    forward(Network, Inputs) -> the output layer's outputs

new([2, 4, 1], Seed) is a network with 2 inputs, a layer of 4 neurons, and an output layer of 1 neuron: each
neuron of a layer has one weight per output of the layer before (per input for the first layer), and a bias.
Weights and biases are random, uniform between -1.0 and 1.0, from Seed, so the same Seed always gives the same
network. Use an explicit random state, not the process's:

    State0 = rand:seed_s(exsss, Seed),      %% the state itself: keep it whole, don't take it apart
    {U, State1} = rand:uniform_s(State0),   %% U is uniform in [0.0, 1.0); pass State1 on to the next draw
    W = 2 * U - 1                           %% uniform in [-1.0, 1.0)

forward/2 feeds Inputs through each layer in turn (layer/2) and returns the last layer's outputs.

Export both, each with a -spec and a one-line comment.

## Acceptance
The tests in test/nn_network_test.erl, given with this card, pass with rebar3 eunit (and the earlier cards' tests still pass). They check:
- new([2, 4, 1], 42) has 2 layers: the first with 4 neurons of 2 weights each, the second with 1 neuron of 4 weights
- every weight and bias of new([3, 5, 2], 7) is between -1.0 and 1.0
- new([2, 4, 1], 42) =:= new([2, 4, 1], 42), and new([2, 4, 1], 42) =/= new([2, 4, 1], 43)
- each layer gets its own random numbers: in new([2, 2, 2], 5) the two layers' first weights differ
- with Net = [[{[1.0, 1.0], -1.5}, {[1.0, 1.0], -0.5}], [{[-2.0, 2.0], -0.5}]],
  forward(Net, [1, 0]) is layer([{[-2.0, 2.0], -0.5}], layer(hd(Net), [1, 0]))
- forward(new([2, 4, 1], 1), [0, 1]) is a list of one number between 0 and 1
