%% eagent_pq_fake: a FAKE ML-DSA backend, for eagent_sig's tests only. It is
%% Ed25519 underneath, with the context string bound into what it signs, so
%% the tests can check that eagent_sig uses the context, demands both
%% signatures and fails on either. It is not post-quantum and never ships.
-module(eagent_pq_fake).
-behaviour(eagent_pq).
-export([keygen/0, sign/3, verify/4]).

keygen() ->
    {Pub, Priv} = crypto:generate_key(eddsa, ed25519),
    {ok, Pub, Priv}.

sign(Msg, Ctx, Priv) when byte_size(Ctx) =< 255 ->
    {ok, crypto:sign(eddsa, none, framed(Msg, Ctx), [Priv, ed25519])}.

verify(Msg, Ctx, Sig, Pub) ->
    try crypto:verify(eddsa, none, framed(Msg, Ctx), Sig, [Pub, ed25519]) catch _:_ -> false end.

framed(Msg, Ctx) -> <<(byte_size(Ctx)):8, Ctx/binary, Msg/binary>>.
