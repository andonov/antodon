%% nn.erl: a small feed-forward neural network, in plain Erlang.
%%
%% How it is represented (plain terms, no processes):
%%   a neuron   {Weights, Bias}: Weights a list of floats, one per input
%%   a layer    a list of neurons, all taking the same inputs
%%   a network  a list of layers, from the first (taking the inputs) to the
%%              output layer; each layer's outputs are the next one's inputs
%%   a sample   {Inputs, Targets}: lists of numbers
%%
%% Every neuron uses the sigmoid activation, 1 / (1 + e^-x).
-module(nn).
