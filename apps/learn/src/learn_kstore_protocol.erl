-module(learn_kstore_protocol).
-export([new/0, new_with_acks/0, step/2, inv/1, unsaved/1]).

%% The learning store's write protocol: apps/learn/proofs/kstore_protocol.lean transcribed.
%% Lean proves there, for every sequence of events, that a write answered ok is saved (acked
%% never newer than saved), that saved never goes back, and that unsaved is reported exactly
%% when some write is not saved. learn_kstore steps this state on every knowledge write and
%% snapshot; learn_kstore_protocol_test runs every sequence of events up to a length against
%% the same invariant (the conformance is tested, not proved).
%%
%% State: rev (knowledge writes), saved (the latest the snapshot holds), unsaved; acked (the
%% writes answered ok) only when made by new_with_acks/0, for the test: the store doesn't
%% keep that list.
%% Events: {write, Ok} (a write and its snapshot, Ok whether that was written),
%% {snapshot, Ok} (the periodic snapshot, of every write so far).

-type state() :: #{rev := non_neg_integer(), saved := non_neg_integer(), unsaved := boolean(),
                   acked => [pos_integer()]}.
-type event() :: {write | snapshot, boolean()}.
-export_type([state/0, event/0]).

-spec new() -> state().
new() -> #{rev => 0, saved => 0, unsaved => false}.

-spec new_with_acks() -> state().
new_with_acks() -> (new())#{acked => []}.

-spec step(state(), event()) -> state().
step(#{rev := R} = S, {write, true}) ->
    ack(R + 1, S#{rev := R + 1, saved := R + 1, unsaved := false});
step(#{rev := R} = S, {write, false}) ->
    S#{rev := R + 1, unsaved := true};
step(#{rev := R} = S, {snapshot, true}) ->
    S#{saved := R, unsaved := false};
step(S, {snapshot, false}) ->
    S.

ack(N, #{acked := A} = S) -> S#{acked := [N | A]};
ack(_, S) -> S.

%% The Lean model's Inv.
-spec inv(state()) -> boolean().
inv(#{rev := R, saved := Sv, unsaved := U} = S) ->
    Sv =< R
        andalso lists:all(fun(A) -> A =< Sv end, maps:get(acked, S, []))
        andalso (U =:= false) =:= (Sv =:= R).

-spec unsaved(state()) -> boolean().
unsaved(#{unsaved := U}) -> U.
