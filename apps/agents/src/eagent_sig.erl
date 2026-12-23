%% eagent_sig: signed statements with hybrid keys, for the agent network
%% (the joint plan with the Averato team, 30 November 2026).
%%
%% A statement is a tag and fields joined by "|", as UTF-8, with no trailing
%% newline: the form FVLLMP already signs (fvllmp-charter-accept|...). No
%% field may contain "|" or a newline; there is no escaping.
%%
%% Every key is a pair: a classical key (Ed25519 for agents, ECDSA P-256 for
%% FVLLMP nodes and owners) and an ML-DSA-65 key (FIPS 204). A signature is
%% both signatures over the same bytes, and counts only if BOTH verify, so a
%% statement stays sound while either algorithm holds. For ML-DSA-65 the
%% statement's tag is also the FIPS 204 context string, so a signature for
%% one kind of statement is never valid as another.
%%
%% ML-DSA-65 comes from a backend (the `pq_backend' setting of the agents
%% application, a module with the eagent_pq behaviour): the Rust component
%% shared with the Averato team, once it exists. Without one, nothing hybrid
%% signs or verifies: the default backend refuses (fail closed).
-module(eagent_sig).

-export([statement/2, keygen/1, keygen/2, sign/3, verify/4, id/1]).
-export([sign_classical/3, verify_classical/4, p256_pub_from_pem/1]).

-type alg() :: ed25519 | ecdsa_p256.
-type pub() :: #{classical := {alg(), binary()}, pq := binary()}.
-type priv() :: #{classical := {alg(), binary()}, pq := term()} | {keyd, binary()}.
-type sigs() :: #{classical := binary(), pq := binary()}.
-export_type([pub/0, priv/0, sigs/0]).

%% ── Statements ──────────────────────────────────────────────────────────────

%% statement(Tag, Fields) -> {ok, Bytes} | {error, Why}: the canonical text.
-spec statement(binary(), [binary()]) -> {ok, binary()} | {error, term()}.
statement(Tag, Fields) when is_binary(Tag), is_list(Fields) ->
    case re:run(Tag, <<"^[a-z0-9][a-z0-9-]{0,62}$">>) of
        nomatch -> {error, {bad_tag, Tag}};
        _ ->
            case [F || F <- Fields, not field_ok(F)] of
                [] -> {ok, iolist_to_binary(lists:join($|, [Tag | Fields]))};
                [Bad | _] -> {error, {bad_field, Bad}}
            end
    end;
statement(Tag, _) ->
    {error, {bad_tag, Tag}}.

field_ok(F) when is_binary(F) ->
    binary:match(F, [<<"|">>, <<"\n">>, <<"\r">>]) =:= nomatch
        andalso unicode:characters_to_binary(F) =:= F;
field_ok(_) ->
    false.

%% ── Keys and identities ─────────────────────────────────────────────────────

%% keygen(ClassicalAlg) -> {ok, Pub, Priv}: a new hybrid key pair.
-spec keygen(alg()) -> {ok, pub(), priv()} | {error, term()}.
keygen(Alg) ->
    {CPub, CPriv} = classical_keygen(Alg),
    case (backend()):keygen() of
        {ok, QPub, QPriv} ->
            {ok, #{classical => {Alg, CPub}, pq => QPub}, #{classical => {Alg, CPriv}, pq => QPriv}};
        {error, _} = E -> E
    end.

%% keygen(ClassicalAlg, Name) -> {ok, Pub, Priv}: a new hybrid key. With a backend
%% that holds keys (keygen_held/2: a key process, as Averato's) it is made and kept
%% there under Name, and Priv is {keyd, Name}: the private keys never enter the
%% Erlang VM. With another backend, Name is unused.
-spec keygen(alg(), binary()) -> {ok, pub(), priv()} | {error, term()}.
keygen(Alg, Name) ->
    B = backend(),
    _ = code:ensure_loaded(B),
    case erlang:function_exported(B, keygen_held, 2) of
        true ->
            case B:keygen_held(Alg, Name) of
                {ok, Pub, _Id} -> {ok, Pub, {keyd, Name}};
                {error, _} = E -> E
            end;
        false -> keygen(Alg)
    end.

classical_keygen(ed25519) -> crypto:generate_key(eddsa, ed25519);
classical_keygen(ecdsa_p256) -> crypto:generate_key(ecdh, secp256r1).

%% id(Pub) -> <<"did:fvllmp:", Hex>>: an identity that commits to BOTH public
%% keys (rule 4 of the hybrid update): one derived from the classical key
%% alone would let a quantum attacker who recovers it bind a new ML-DSA key.
%% The bytes hashed (the agent network formats v0.1, §1.2): plain
%% concatenation of the classical algorithm's name ("ed25519" or
%% "ecdsa-p256"), its raw public key (32 bytes, or the 65-byte SEC1
%% uncompressed point), "ml-dsa-65" and the ML-DSA-65 public key. The key
%% lengths are fixed, so the layout is unambiguous.
-spec id(pub()) -> binary().
id(#{classical := {Alg, CPub}, pq := QPub}) ->
    H = crypto:hash(sha256, [alg_name(Alg), CPub, <<"ml-dsa-65">>, QPub]),
    <<"did:fvllmp:", (binary:encode_hex(H, lowercase))/binary>>.

alg_name(ed25519) -> <<"ed25519">>;
alg_name(ecdsa_p256) -> <<"ecdsa-p256">>.

%% ── Signing and verifying ───────────────────────────────────────────────────

%% sign(Tag, Fields, Priv) -> {ok, Statement, Sigs}: both signatures.
-spec sign(binary(), [binary()], priv()) -> {ok, binary(), sigs()} | {error, term()}.
sign(Tag, Fields, {keyd, Name}) ->
    %% both signatures by the backend that holds the key (sign_held/2)
    case statement(Tag, Fields) of
        {ok, Msg} ->
            case (backend()):sign_held(Name, Msg) of
                {ok, Sigs} -> {ok, Msg, Sigs};
                {error, _} = E -> E
            end;
        E -> E
    end;
sign(Tag, Fields, #{classical := C, pq := Q}) ->
    case statement(Tag, Fields) of
        {ok, Msg} ->
            case (backend()):sign(Msg, Tag, Q) of
                {ok, QSig} -> {ok, Msg, #{classical => sign_classical(Msg, C, Tag), pq => QSig}};
                {error, _} = E -> E
            end;
        E -> E
    end.

%% verify(Tag, Fields, Pub, Sigs) -> ok | {error, Why}: ok only if BOTH
%% signatures verify. Why names which failed: classical, pq or both (or the
%% statement, or a missing ML-DSA backend).
-spec verify(binary(), [binary()], pub(), sigs()) -> ok | {error, term()}.
verify(Tag, Fields, #{classical := C, pq := QPub}, #{classical := CSig, pq := QSig}) ->
    case statement(Tag, Fields) of
        {ok, Msg} ->
            COk = verify_classical(Msg, CSig, C, Tag),
            case (backend()):verify(Msg, Tag, QSig, QPub) of
                {error, _} = E -> E;
                QOk ->
                    case {COk, QOk} of
                        {true, true} -> ok;
                        {false, true} -> {error, classical};
                        {true, false} -> {error, pq};
                        {false, false} -> {error, both}
                    end
            end;
        E -> E
    end;
verify(_, _, _, _) ->
    {error, bad_signatures}.

%% The classical half alone: Ed25519, or ECDSA P-256 with SHA-256 (DER), as
%% FVLLMP's node and owner keys sign. Exported for checking FVLLMP's existing
%% classical records; never enough by itself for a hybrid statement.
-spec sign_classical(binary(), {alg(), binary()}, binary()) -> binary().
sign_classical(Msg, {ed25519, Priv}, _Tag) -> crypto:sign(eddsa, none, Msg, [Priv, ed25519]);
sign_classical(Msg, {ecdsa_p256, Priv}, _Tag) -> crypto:sign(ecdsa, sha256, Msg, [Priv, secp256r1]).

-spec verify_classical(binary(), binary(), {alg(), binary()}, binary()) -> boolean().
verify_classical(Msg, Sig, {ed25519, Pub}, _Tag) when byte_size(Pub) =:= 32 ->
    catch_false(fun() -> crypto:verify(eddsa, none, Msg, Sig, [Pub, ed25519]) end);
verify_classical(Msg, Sig, {ecdsa_p256, Pub}, _Tag) when byte_size(Pub) =:= 65 ->
    catch_false(fun() -> crypto:verify(ecdsa, sha256, Msg, Sig, [Pub, secp256r1]) end);
verify_classical(_, _, _, _) ->
    false.

catch_false(F) ->
    try F() =:= true catch _:_ -> false end.

%% p256_pub_from_pem(Pem) -> {ok, Point}: the 65-byte point of a P-256 public
%% key or certificate in PEM (FVLLMP's owner_pub, node.crt).
-spec p256_pub_from_pem(binary()) -> {ok, binary()} | {error, term()}.
p256_pub_from_pem(Pem) ->
    try
        [Entry | _] = public_key:pem_decode(Pem),
        Key = case Entry of
                  {'Certificate', _, _} ->
                      Cert = public_key:pem_entry_decode(Entry),
                      element(8, element(2, Cert));     %% subjectPublicKeyInfo
                  _ -> public_key:pem_entry_decode(Entry)
              end,
        {ok, point(Key)}
    catch _:Why -> {error, {bad_pem, Why}}
    end.

point({{'ECPoint', P}, {namedCurve, {1, 2, 840, 10045, 3, 1, 7}}}) -> P;
point({'SubjectPublicKeyInfo', _, P}) when is_binary(P) -> P;
point({'SubjectPublicKeyInfo', {'AlgorithmIdentifier', _, _}, P}) -> P;
point(Other) -> error({not_p256, Other}).

backend() ->
    application:get_env(agents, pq_backend, eagent_pq_none).
