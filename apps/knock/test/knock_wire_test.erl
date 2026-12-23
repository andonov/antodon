%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% knock_wire_test.erl — a knock made and checked: for this host only, by a
%% listed peer's key, fresh, once; the peers file.
-module(knock_wire_test).
-include_lib("eunit/include/eunit.hrl").

keys() -> {Pub, Priv} = crypto:generate_key(eddsa, ed25519), {Priv, Pub}.

peer(Name, Pub) -> #{name => Name, key => Pub, fp => knock_wire:fingerprint(Pub), from => [], ttl => 300}.

never(_, _) -> false.

-define(SRC, {198, 51, 100, 20}).

knock_test() ->
    {APriv, APub} = keys(),        %% the sender, lab-a
    {_BPriv, BPub} = keys(),       %% the receiver, this host
    Now = erlang:system_time(millisecond),
    K = knock_wire:encode(APriv, APub, BPub, Now, 120),
    ?assertEqual(110, byte_size(K)),
    Peers = [peer(<<"lab-a">>, APub)],
    {ok, #{name := <<"lab-a">>}, 120} = knock_wire:verify(K, ?SRC, Now + 500, BPub, Peers, fun never/2),
    %% the peer's ttl caps what it asks
    {ok, _, 60} = knock_wire:verify(K, ?SRC, Now, BPub, [(peer(<<"lab-a">>, APub))#{ttl := 60}], fun never/2),
    %% replayed
    {error, <<"replayed", _/binary>>} = knock_wire:verify(K, ?SRC, Now, BPub, Peers, fun(_, _) -> true end),
    %% for another host
    {_, CPub} = keys(),
    {error, <<"not for this host">>} = knock_wire:verify(K, ?SRC, Now, CPub, Peers, fun never/2),
    %% from no listed peer
    {error, <<"from no known peer">>} = knock_wire:verify(K, ?SRC, Now, BPub, [], fun never/2),
    %% stale, or from the future
    {error, <<"too old", _/binary>>} = knock_wire:verify(K, ?SRC, Now + 31_000, BPub, Peers, fun never/2),
    {error, <<"too old", _/binary>>} = knock_wire:verify(K, ?SRC, Now - 31_000, BPub, Peers, fun never/2),
    %% a byte changed: the signature fails (the ttl, here)
    <<Head:44/binary, _Ttl:16, Sig/binary>> = K,
    {error, <<"bad signature", _/binary>>} =
        knock_wire:verify(<<Head/binary, 3600:16, Sig/binary>>, ?SRC, Now, BPub, Peers, fun never/2),
    %% signed by a key that claims to be lab-a's
    {MPriv, _} = keys(),
    Forged = knock_wire:encode(MPriv, APub, BPub, Now, 120),
    {error, <<"bad signature", _/binary>>} = knock_wire:verify(Forged, ?SRC, Now, BPub, Peers, fun never/2),
    %% from= limits where its knocks may come from
    Limited = [(peer(<<"lab-a">>, APub))#{from := [<<"203.0.113.0/24">>]}],
    {error, <<"from an address", _/binary>>} = knock_wire:verify(K, ?SRC, Now, BPub, Limited, fun never/2),
    {ok, _, _} = knock_wire:verify(K, {203, 0, 113, 9}, Now, BPub, Limited, fun never/2),
    %% not a knock at all
    {error, <<"not a knock">>} = knock_wire:verify(<<"AKN1 hello">>, ?SRC, Now, BPub, Peers, fun never/2),
    {error, <<"not a knock">>} = knock_wire:verify(<<K/binary, 0>>, ?SRC, Now, BPub, Peers, fun never/2).

%% Each knock is new (a fresh nonce): two in the same millisecond differ.
nonce_test() ->
    {P, Pub} = keys(),
    ?assertNotEqual(knock_wire:encode(P, Pub, Pub, 1, 60), knock_wire:encode(P, Pub, Pub, 1, 60)).

peers_test() ->
    {_, A} = keys(), {_, B} = keys(), {_, C} = keys(),
    A64 = base64:encode(A), B64 = base64:encode(B), C64 = base64:encode(C),
    Text = iolist_to_binary([
        "# Antodon hosts\n",
        "lab-a ", A64, " 203.0.113.5:62201 from=203.0.113.0/24,2001:db8::/32 ttl=60\n",
        "\n",
        "lab-b   ", B64, "   [2001:db8::b]:7000   # a comment\n",
        "laptop ", C64, "\n",
        "bad name ", A64, "\n",
        "short ", base64:encode(<<1, 2, 3>>), "\n",
        "lab-c ", C64, " host:notaport\n",
        "lab-d ", C64, " ttl=5\n"]),
    {Peers, Bad} = knock_wire:parse_peers(Text),
    [#{name := <<"lab-a">>, key := A, host := <<"203.0.113.5">>, port := 62201, ttl := 60,
       from := [<<"203.0.113.0/24">>, <<"2001:db8::/32">>]},
     #{name := <<"lab-b">>, host := <<"2001:db8::b">>, port := 7000, from := [], ttl := 300},
     #{name := <<"laptop">>, host := null, port := null}] = Peers,
    ?assertEqual([6, 7, 8, 9], [N || {N, _} <- Bad]),
    ?assertEqual(<<"lab-a ", A64/binary>>, knock_wire:peer_line(#{name => <<"lab-a">>, key => A})).
