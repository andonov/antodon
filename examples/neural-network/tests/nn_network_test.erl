%%% Card 2: a network and its forward pass.
-module(nn_network_test).
-include_lib("eunit/include/eunit.hrl").

shape_test() ->
    [L1, L2] = nn:new([2, 4, 1], 42),
    ?assertEqual(4, length(L1)),
    ?assert(lists:all(fun({Ws, _}) -> length(Ws) =:= 2 end, L1)),
    ?assertMatch([{[_, _, _, _], _}], L2).

range_test() ->
    Numbers = lists:flatten([[B | Ws] || L <- nn:new([3, 5, 2], 7), {Ws, B} <- L]),
    ?assertEqual(5 * 3 + 5 + 2 * 5 + 2, length(Numbers)),
    ?assert(lists:all(fun(X) -> X >= -1.0 andalso X =< 1.0 end, Numbers)).

seed_test() ->
    ?assertEqual(nn:new([2, 4, 1], 42), nn:new([2, 4, 1], 42)),
    ?assertNotEqual(nn:new([2, 4, 1], 42), nn:new([2, 4, 1], 43)),
    %% each layer its own random numbers, not the first layer's again
    [[{W1, _} | _], [{W2, _} | _]] = nn:new([2, 2, 2], 5),
    ?assertNotEqual(W1, W2).

forward_test() ->
    Net = [[{[1.0, 1.0], -1.5}, {[1.0, 1.0], -0.5}], [{[-2.0, 2.0], -0.5}]],
    ?assertEqual(nn:layer([{[-2.0, 2.0], -0.5}], nn:layer(hd(Net), [1, 0])), nn:forward(Net, [1, 0])),
    [O] = nn:forward(nn:new([2, 4, 1], 1), [0, 1]),
    ?assert(O > 0 andalso O < 1).
