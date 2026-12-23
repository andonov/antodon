## What
The third step of the neural network in src/nn.erl, which has sigmoid/1, activate/2, layer/2, new/2 and forward/2.
Add how wrong the network is, and the error terms backpropagation needs. Four small functions:

    loss(Network, Samples) -> the mean over Samples of the summed squared error
    outputs(Network, Inputs) -> [Inputs, Layer1's outputs, Layer2's outputs, ..., the last layer's outputs]
    output_deltas(Outputs, Targets) -> the output layer's error terms
    hidden_deltas(NextLayer, NextDeltas, Outs) -> a hidden layer's error terms

- loss/2: a sample is {Inputs, Targets}; its error is the sum over the outputs of (Output - Target)^2, where the
  outputs are forward(Network, Inputs); loss is the mean of the samples' errors.
- outputs/2: the forward pass that keeps everything: the inputs first, then each layer's outputs in turn (layer/2).
  Its last element is forward(Network, Inputs).
- output_deltas/2: for each output O and its target T, (O - T) * O * (1 - O).
- hidden_deltas/3: for neuron j of a hidden layer whose outputs are Outs, with NextLayer the layer after it and
  NextDeltas that layer's error terms: (the sum over NextLayer's neurons i of NextDeltas_i * weight j of neuron i)
  * Out_j * (1 - Out_j). Weight j of a neuron {Weights, Bias} is lists:nth(J, Weights).

Export the four, each with a -spec and a one-line comment.

## Acceptance
The tests in test/nn_error_test.erl, given with this card, pass with rebar3 eunit (and the earlier cards' tests still pass). They check:
- loss([[{[0.0], 0.0}]], [{[1], [1]}]) is 0.25 (the output is 0.5)
- with Net = [[{[1.0, 1.0], -1.5}, {[1.0, 1.0], -0.5}], [{[-2.0, 2.0], -0.5}]]: outputs(Net, [1, 0]) has 3 elements,
  the first [1, 0], the second layer(hd(Net), [1, 0]), and the last forward(Net, [1, 0])
- output_deltas([0.5], [1]) is [-0.125]
- hidden_deltas([{[2.0, -1.0], 0.0}], [0.1], [0.5, 0.25]) is [0.05, -0.01875]
