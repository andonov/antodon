#!/usr/bin/env escript
%% The network eagent wrote (work/nn) learns XOR: its loss as it trains, then its answers.
main(_) ->
    Xor = [{[0, 0], [0]}, {[0, 1], [1]}, {[1, 0], [1]}, {[1, 1], [0]}],
    Net0 = nn:new([2, 4, 1], 1),
    io:format("a new network: 2 inputs, 4 hidden neurons, 1 output; its loss on XOR: ~.4f~n", [nn:loss(Net0, Xor)]),
    Final = lists:foldl(fun(Step, Net) ->
                            Next = nn:train(Net, Xor, 0.5, 1000),
                            io:format("after ~5b epochs: loss ~.4f~n", [Step * 1000, nn:loss(Next, Xor)]),
                            Next
                        end, Net0, lists:seq(1, 10)),
    io:format("~nits answers:~n"),
    [begin
         [Out] = nn:forward(Final, [A, B]),
         io:format("  ~p xor ~p -> ~.3f  (~p)~n", [A, B, Out, round(Out)])
     end || {[A, B], _} <- Xor],
    ok.
