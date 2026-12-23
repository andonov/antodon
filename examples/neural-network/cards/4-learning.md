## What
The last step of the neural network in src/nn.erl, which has the forward pass (layer/2, forward/2, new/2) and the
error terms of one layer (loss/2, outputs/2, output_deltas/2, hidden_deltas/3). Teach it, by backpropagation:

    deltas(Network, LayerOutputs, Targets) -> every layer's error terms, the first layer's first
    update_layer(Layer, Deltas, Inputs, Rate) -> the layer after one gradient step
    train_step(Network, Inputs, Targets, Rate) -> the network after one gradient step on one sample
    train(Network, Samples, Rate, Epochs) -> the network after Epochs passes over Samples

- deltas/3: LayerOutputs are each layer's outputs, first layer first (tl(outputs(Network, Inputs))). Write it as a
  recursion on the two lists, in two clauses:
  - one layer left, [Layer] with its outputs [Outs]: its error terms are output_deltas(Outs, Targets), so the result
    is [output_deltas(Outs, Targets)];
  - otherwise, [_Layer | Rest] with [Outs | RestOuts]: first Later = deltas(Rest, RestOuts, Targets), the error
    terms of the rest of the network; the head of Later is the next layer's error terms, and the next layer is
    hd(Rest). This layer's error terms are hidden_deltas(hd(Rest), hd(Later), Outs), and the result is them
    followed by Later.
- update_layer/4: each neuron {Weights, Bias} with its error term D, on the Inputs the layer received: every weight W
  with its input X becomes W - Rate * D * X, and the bias B becomes B - Rate * D.
- train_step/4, exactly this shape:

      Acts = outputs(Network, Inputs),           %% [Inputs, Layer1's outputs, ..., the last layer's outputs]
      LayerInputs = lists:droplast(Acts),        %% what each layer received
      LayerOutputs = tl(Acts),                   %% what each layer gave
      Deltas = deltas(Network, LayerOutputs, Targets),
      [update_layer(L, D, I, Rate) || {L, D, I} <- lists:zip3(Network, Deltas, LayerInputs)]

- train/4: Epochs passes over Samples, one train_step per sample, in order; train(Net, Samples, Rate, 0) is Net.

Export the four, each with a -spec and a one-line comment.

## Acceptance
The tests in test/nn_learning_test.erl, given with this card, pass with rebar3 eunit (and the earlier cards' tests
still pass). They check, with
Xor = [{[0, 0], [0]}, {[0, 1], [1]}, {[1, 0], [1]}, {[1, 1], [0]}] and
Init = [[{[0.5, -0.4], 0.1}, {[-0.3, 0.8], -0.2}, {[0.7, 0.6], 0.0}, {[-0.6, -0.5], 0.3}], [{[0.4, -0.7, 0.5, -0.3], 0.1}]]:
- with Net = [[{[1.0, 1.0], -1.5}, {[1.0, 1.0], -0.5}], [{[-2.0, 2.0], -0.5}]] and its outputs on [1, 0]:
  deltas(Net, tl(outputs(Net, [1, 0])), [1]) is [[0.0590479, -0.0590479], [-0.1256319]]
- update_layer([{[1.0, 2.0], 0.5}], [0.1], [1, 0], 0.5) is [{[0.95, 2.0], 0.45}]
- train_step(Init, [1, 0], [1], 0.5) has a smaller loss on [{[1, 0], [1]}] than Init has
- train(Init, Xor, 0.5, 0) =:= Init
- Trained = train(Init, Xor, 0.5, 10000): loss(Trained, Xor) < 0.01, and forward(Trained, I) rounds to the target for
  each of the four samples (it has learned XOR)
