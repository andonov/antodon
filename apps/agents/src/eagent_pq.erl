%% eagent_pq: what eagent needs of an ML-DSA-65 implementation (FIPS 204).
%% eagent_sig calls it for the post-quantum half of every hybrid signature.
%%
%% The real backend is the Rust component shared with the Averato team: its
%% verifier as a NIF (no secrets), and signing in a separate key process on
%% each node, so private keys never sit in the Erlang VM (and so never in a
%% crash dump), and a crash in the crypto never stops the node.
-module(eagent_pq).

%% A new key pair. Priv may be a reference to a key held by the key process.
-callback keygen() -> {ok, Pub :: binary(), Priv :: term()} | {error, term()}.
%% Ctx is the FIPS 204 context string (the statement's tag, at most 255 bytes).
-callback sign(Msg :: binary(), Ctx :: binary(), Priv :: term()) -> {ok, binary()} | {error, term()}.
-callback verify(Msg :: binary(), Ctx :: binary(), Sig :: binary(), Pub :: binary()) ->
    boolean() | {error, term()}.
%% Optional, for a backend that holds keys outside the VM (a key process): a new hybrid key
%% under Name (Pub is eagent_sig's pub(): both public keys), and both signatures of Msg by
%% it. eagent_sig keeps such a key's private part as {keyd, Name}: held by the backend.
-callback keygen_held(ClassicalAlg :: atom(), Name :: binary()) -> {ok, Pub :: map(), Id :: term()} | {error, term()}.
-callback sign_held(Name :: binary(), Msg :: binary()) -> {ok, Sigs :: map()} | {error, term()}.
-optional_callbacks([keygen_held/2, sign_held/2]).
