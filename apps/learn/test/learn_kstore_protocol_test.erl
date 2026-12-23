-module(learn_kstore_protocol_test).
-include_lib("eunit/include/eunit.hrl").

%% The Erlang transitions against the Lean model's invariant (proofs/kstore_protocol.lean),
%% over every sequence of the four events up to length 8 (87,380 sequences), and the two
%% step properties the Lean file proves: an acknowledgement is never taken back, saved
%% never goes back.
every_sequence_test() ->
    Events = [{write, true}, {write, false}, {snapshot, true}, {snapshot, false}],
    Check = fun Walk(_, 0) -> ok;
                Walk(S, N) ->
                    [begin
                         S1 = learn_kstore_protocol:step(S, E),
                         ?assert(learn_kstore_protocol:inv(S1)),
                         ?assert(maps:get(saved, S1) >= maps:get(saved, S)),
                         ?assertEqual([], maps:get(acked, S) -- maps:get(acked, S1)),
                         Walk(S1, N - 1)
                     end || E <- Events],
                    ok
            end,
    S0 = learn_kstore_protocol:new_with_acks(),
    ?assert(learn_kstore_protocol:inv(S0)),
    ok = Check(S0, 8).

%% A failed write, then a good snapshot: unsaved, then saved; nothing was acknowledged.
example_test() ->
    S1 = learn_kstore_protocol:step(learn_kstore_protocol:new_with_acks(), {write, false}),
    #{unsaved := true, acked := []} = S1,
    #{unsaved := false, saved := 1, acked := []} = learn_kstore_protocol:step(S1, {snapshot, true}).
