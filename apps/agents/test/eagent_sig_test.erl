-module(eagent_sig_test).
-include_lib("eunit/include/eunit.hrl").

%% Hybrid signed statements (eagent_sig), with a fake ML-DSA backend, and
%% FVLLMP's existing classical format checked from its test example.

-define(TAG, <<"fvllmp-charter-agent">>).
-define(H, <<"9ec14806151afae3aa51a8861ca4788cfe39727d32c22fab8d1f92f30daae3eb">>).

with_fake(F) ->
    application:set_env(agents, pq_backend, eagent_pq_fake),
    try F() after application:unset_env(agents, pq_backend) end.

statement_test() ->
    ?assertEqual({ok, <<"fvllmp-charter-agent|a|b">>}, eagent_sig:statement(?TAG, [<<"a">>, <<"b">>])),
    ?assertEqual({error, {bad_field, <<"a|b">>}}, eagent_sig:statement(?TAG, [<<"a|b">>])),
    ?assertEqual({error, {bad_field, <<"a\nb">>}}, eagent_sig:statement(?TAG, [<<"a\nb">>])),
    ?assertMatch({error, {bad_tag, _}}, eagent_sig:statement(<<"Bad Tag">>, [])),
    ?assertMatch({error, {bad_field, _}}, eagent_sig:statement(?TAG, [not_a_binary])).

hybrid_round_trip_test() ->
    with_fake(fun() ->
        [begin
             {ok, Pub, Priv} = eagent_sig:keygen(Alg),
             Fields = [?H, eagent_sig:id(Pub), <<"2026-12-01T10:00:00Z">>],
             {ok, Msg, Sigs} = eagent_sig:sign(?TAG, Fields, Priv),
             ?assertEqual(iolist_to_binary([?TAG, "|", lists:join("|", Fields)]), Msg),
             ?assertEqual(ok, eagent_sig:verify(?TAG, Fields, Pub, Sigs))
         end || Alg <- [ed25519, ecdsa_p256]]
    end).

both_halves_required_test() ->
    with_fake(fun() ->
        {ok, Pub, Priv} = eagent_sig:keygen(ed25519),
        F = [?H, <<"x">>],
        {ok, _, #{classical := C, pq := Q} = Sigs} = eagent_sig:sign(?TAG, F, Priv),
        Flip = fun(<<B, R/binary>>) -> <<(B bxor 1), R/binary>> end,
        ?assertEqual({error, classical}, eagent_sig:verify(?TAG, F, Pub, Sigs#{classical := Flip(C)})),
        ?assertEqual({error, pq}, eagent_sig:verify(?TAG, F, Pub, Sigs#{pq := Flip(Q)})),
        ?assertEqual({error, both}, eagent_sig:verify(?TAG, F, Pub, #{classical => Flip(C), pq => Flip(Q)})),
        %% another statement's fields, or the same bytes under another tag (the ML-DSA context)
        ?assertEqual({error, both}, eagent_sig:verify(?TAG, [?H, <<"y">>], Pub, Sigs)),
        ?assertMatch({error, _}, eagent_sig:verify(<<"fvllmp-charter-operator">>, F, Pub, Sigs)),
        ?assertEqual({error, bad_signatures}, eagent_sig:verify(?TAG, F, Pub, #{classical => C}))
    end).

fails_closed_without_ml_dsa_test() ->
    application:unset_env(agents, pq_backend),
    ?assertEqual({error, no_ml_dsa}, eagent_sig:keygen(ed25519)),
    {_, CPriv} = crypto:generate_key(eddsa, ed25519),
    ?assertEqual({error, no_ml_dsa}, eagent_sig:sign(?TAG, [<<"a">>], #{classical => {ed25519, CPriv}, pq => none})),
    ?assertEqual({error, no_ml_dsa},
                 eagent_sig:verify(?TAG, [<<"a">>], #{classical => {ed25519, <<0:256>>}, pq => <<>>},
                                   #{classical => <<>>, pq => <<>>})).

id_commits_to_both_keys_test() ->
    with_fake(fun() ->
        {ok, #{classical := C, pq := Q} = P, _} = eagent_sig:keygen(ed25519),
        Id = eagent_sig:id(P),
        ?assertMatch(<<"did:fvllmp:", _:64/binary>>, Id),
        ?assertEqual(Id, eagent_sig:id(#{classical => C, pq => Q})),
        {ok, #{pq := Q2}, _} = eagent_sig:keygen(ed25519),
        ?assertNotEqual(Id, eagent_sig:id(P#{pq := Q2})),
        {Alg, CPub} = C,
        <<B, R/binary>> = CPub,
        ?assertNotEqual(Id, eagent_sig:id(P#{classical := {Alg, <<(B bxor 1), R/binary>>}}))
    end).

%% FVLLMP's classical records today (its test example): the same statements
%% and ECDSA P-256 signatures verify here, so the hybrid form extends them.
fvllmp_classical_format_test() ->
    D = filename:join(code:lib_dir(agents), "../../../../apps/agents/test/fixtures/fvllmp-charter-example"),
    Dir = case filelib:is_dir(D) of true -> D; false -> "apps/agents/test/fixtures/fvllmp-charter-example" end,
    {ok, CertPem} = file:read_file(filename:join(Dir, "node.crt")),
    {ok, NodePub} = eagent_sig:p256_pub_from_pem(CertPem),
    {ok, AccJ} = file:read_file(filename:join(Dir, "acceptance.json")),
    {ok, OwnJ} = file:read_file(filename:join(Dir, "owner.json")),
    A = json:decode(AccJ),
    O = json:decode(OwnJ),
    {ok, OwnerPub} = eagent_sig:p256_pub_from_pem(maps:get(<<"owner_pub">>, O)),
    Get = fun(M, K) -> maps:get(K, M) end,
    {ok, AccMsg} = eagent_sig:statement(<<"fvllmp-charter-accept">>,
                                        [Get(A, <<"charter_hash">>), Get(A, <<"node">>), Get(A, <<"accepted_at">>),
                                         Get(A, <<"cert_sha256">>), Get(A, <<"accepted_by">>)]),
    {ok, OwnMsg} = eagent_sig:statement(<<"fvllmp-charter-owner">>,
                                        [Get(A, <<"charter_hash">>), Get(A, <<"node">>), Get(A, <<"accepted_at">>),
                                         Get(A, <<"accepted_by">>)]),
    {ok, BindMsg} = eagent_sig:statement(<<"fvllmp-owner">>,
                                         [Get(O, <<"node">>), Get(O, <<"owner">>), Get(O, <<"owner_sha256">>)]),
    Sig = fun(M, K) -> base64:decode(maps:get(K, M)) end,
    ?assert(eagent_sig:verify_classical(AccMsg, Sig(A, <<"signature">>), {ecdsa_p256, NodePub}, <<>>)),
    ?assert(eagent_sig:verify_classical(OwnMsg, Sig(A, <<"owner_signature">>), {ecdsa_p256, OwnerPub}, <<>>)),
    ?assert(eagent_sig:verify_classical(BindMsg, Sig(O, <<"node_signature">>), {ecdsa_p256, NodePub}, <<>>)),
    ?assert(eagent_sig:verify_classical(BindMsg, Sig(O, <<"owner_signature">>), {ecdsa_p256, OwnerPub}, <<>>)),
    %% and not with the other key
    ?assertNot(eagent_sig:verify_classical(AccMsg, Sig(A, <<"signature">>), {ecdsa_p256, OwnerPub}, <<>>)).

%% The Averato team's hybrid test vectors (averato_pq, test-only keys from
%% public seeds): the identities, and the classical half of each signature.
%% The ML-DSA-65 half is checked once the shared component is the backend.
averato_vectors_test() ->
    D = filename:join(code:lib_dir(agents), "../../../../apps/agents/test/fixtures"),
    Dir = case filelib:is_dir(D) of true -> D; false -> "apps/agents/test/fixtures" end,
    case file:read_file(filename:join(Dir, "averato-hybrid-vectors-v1.json")) of
        {error, enoent} -> ?debugMsg("SKIPPED: averato-hybrid-vectors-v1.json is not here (kept out of the published tree)");
        {ok, J} -> averato_vectors(J)
    end.

averato_vectors(J) ->
    #{<<"keys">> := Keys, <<"cases">> := Cases} = json:decode(J),
    Hex = fun(B) -> binary:decode_hex(B) end,
    Pub = fun(#{<<"ed25519_pub">> := C, <<"ml_dsa_65_pub">> := Q}) -> #{classical => {ed25519, Hex(C)}, pq => Hex(Q)};
             (#{<<"p256_pub">> := C, <<"ml_dsa_65_pub">> := Q}) -> #{classical => {ecdsa_p256, Hex(C)}, pq => Hex(Q)}
          end,
    Ids = maps:from_list([{maps:get(<<"id">>, K), Pub(K)} || _ := K <- Keys]),
    [?assertEqual(Id, eagent_sig:id(P)) || Id := P <- Ids],
    ?assert(length(Cases) >= 3),
    [begin
         #{<<"statement">> := St, <<"context">> := Ctx, <<"classical_sig">> := CSig} = C,
         [Tag | _] = binary:split(St, <<"|">>),
         ?assertEqual(Tag, Ctx),
         %% the signer: the key whose classical algorithm the case names
         Alg = case maps:get(<<"classical">>, C) of <<"ed25519">> -> ed25519; <<"ecdsa-p256">> -> ecdsa_p256 end,
         Signers = [P || _ := #{classical := {A, _}} = P <- Ids, A =:= Alg],
         ?assert(lists:any(fun(#{classical := K}) -> eagent_sig:verify_classical(St, Hex(CSig), K, Ctx) end, Signers))
     end || C <- Cases].
