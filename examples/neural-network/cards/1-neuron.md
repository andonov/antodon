## What
The first step of a small neural network in src/nn.erl (read the module's comment: how neurons, layers and
networks are represented). Add one neuron and one layer:

    sigmoid(X) -> 1 / (1 + e^-X)
    activate(Neuron, Inputs) -> the neuron's output
    layer(Layer, Inputs) -> the outputs of every neuron in Layer, in order

A neuron {Weights, Bias} outputs sigmoid(sum of Weight_i * Input_i, plus Bias). Weights and Inputs have the same
length. A layer's output is the list of its neurons' outputs.

Export the three functions, each with a -spec and a one-line comment.

## Acceptance
The tests in test/nn_neuron_test.erl, given with this card, pass with rebar3 eunit (and the earlier cards' tests still pass). They check:
- sigmoid(0) is 0.5; sigmoid(2) is 0.8807970779778823; sigmoid(-2) is 1 - sigmoid(2)
- activate({[1.0, 1.0], -1.5}, [1, 1]) is sigmoid(0.5); activate({[0.5, -1.0], 0.0}, [0, 0]) is 0.5
- layer([{[1.0], 0.0}, {[-1.0], 0.0}], [2]) is [sigmoid(2), sigmoid(-2)]
