-module(eagent_keyd_test).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

%% The real averato_pq component (native/build.sh): the key process signs,
%% the NIF verifies ML-DSA-65, and eagent_sig needs both halves. Skipped,
%% saying so, where the native parts have not been built.

%% averato_pq (the Averato team's library) is not part of eagent (2026-12-17): its tests run only where it is
%% installed, the module as well as its built files; files left from an old build are not enough.
built() -> code:which(averato_pq) =/= non_existing andalso built_files().

built_files() ->
    P = code:priv_dir(agents),
    filelib:is_regular(filename:join(P, "averato-pq-keyd"))
        andalso filelib:is_regular(filename:join(P, "libaverato_pq_nif.so")).

keyd_test_() ->
    case built() of
        false ->
            ?debugMsg("SKIPPED: averato_pq is not built (native/build.sh)"),
            [];
        true ->
            {setup,
             fun() ->
                 Dir = "/tmp/eagent-keyd-test-" ++ integer_to_list(erlang:unique_integer([positive])),
                 application:set_env(agents, pq_backend, eagent_pq_averato),
                 {ok, _} = eagent_keyd:start_link(#{dir => Dir ++ "/keys", socket => Dir ++ ".sock"}),
                 Dir
             end,
             fun(Dir) ->
                 eagent_keyd:stop(),
                 application:unset_env(agents, pq_backend),
                 os:cmd("rm -rf " ++ Dir)
             end,
             fun(Dir) ->
                 [{"keys, identities, signing, both halves", fun round_trip/0},
                  {"never overwritten; bad names refused", fun never_overwritten/0},
                  {"key files are private", fun() -> private_files(Dir) end},
                  {"the vectors' ML-DSA half verifies", fun vectors_ml_dsa/0}]
             end}
    end.

round_trip() ->
    [begin
         Name = <<"agent-", (atom_to_binary(Alg))/binary>>,
         {ok, Pub, {keyd, Name} = Priv} = eagent_sig:keygen(Alg, Name),
         {ok, Pub, Id} = eagent_keyd:pub(Name),
         ?assertEqual(Id, eagent_sig:id(Pub)),
         ?assertEqual(1952, byte_size(maps:get(pq, Pub))),
         Fields = [<<"9ec14806151afae3aa51a8861ca4788cfe39727d32c22fab8d1f92f30daae3eb">>, Id],
         {ok, _, #{classical := C, pq := Q} = Sigs} = eagent_sig:sign(<<"fvllmp-charter-agent">>, Fields, Priv),
         ?assertEqual(3309, byte_size(Q)),
         ?assertEqual(ok, eagent_sig:verify(<<"fvllmp-charter-agent">>, Fields, Pub, Sigs)),
         Flip = fun(<<B, R/binary>>) -> <<(B bxor 1), R/binary>> end,
         ?assertEqual({error, pq}, eagent_sig:verify(<<"fvllmp-charter-agent">>, Fields, Pub, Sigs#{pq := Flip(Q)})),
         ?assertEqual({error, classical}, eagent_sig:verify(<<"fvllmp-charter-agent">>, Fields, Pub, Sigs#{classical := Flip(C)})),
         %% the context: the same bytes under another tag do not verify
         ?assertMatch({error, _}, eagent_sig:verify(<<"fvllmp-charter-operator">>, Fields, Pub, Sigs))
     end || Alg <- [ed25519, ecdsa_p256]].

never_overwritten() ->
    {ok, P1, _} = eagent_sig:keygen(ed25519, <<"keep-me">>),
    ?assertMatch({error, _}, eagent_sig:keygen(ed25519, <<"keep-me">>)),
    ?assertMatch({ok, P1, _}, eagent_keyd:pub(<<"keep-me">>)),
    ?assertMatch({error, {bad_key_name, _}}, eagent_keyd:new(<<"../escape">>, ed25519)),
    ?assertMatch({error, {bad_key_name, _}}, eagent_keyd:sign(<<"a/b">>, <<"t|x">>)),
    ?assertMatch({error, _}, eagent_keyd:sign(<<"no-such-key">>, <<"fvllmp-x|y">>)).

private_files(Dir) ->
    Keys = Dir ++ "/keys",
    {ok, #file_info{mode = DM}} = file:read_file_info(Keys),
    ?assertEqual(8#700, DM band 8#777),
    {ok, Files} = file:list_dir(Keys),
    ?assert(Files =/= []),
    [begin
         {ok, #file_info{mode = M}} = file:read_file_info(filename:join(Keys, F)),
         ?assertEqual(0, M band 8#077)
     end || F <- Files],
    {ok, #file_info{mode = SM}} = file:read_file_info(Dir ++ ".sock"),
    ?assertEqual(0, SM band 8#077).

%% The Averato team's vectors, now with their ML-DSA-65 half (through the NIF).
vectors_ml_dsa() ->
    D = filename:join(code:lib_dir(agents), "../../../../apps/agents/test/fixtures"),
    Dir = case filelib:is_dir(D) of true -> D; false -> "apps/agents/test/fixtures" end,
    {ok, J} = file:read_file(filename:join(Dir, "averato-hybrid-vectors-v1.json")),
    #{<<"keys">> := Keys, <<"cases">> := Cases} = json:decode(J),
    Hex = fun binary:decode_hex/1,
    Pubs = [#{classical => case K of #{<<"ed25519_pub">> := C} -> {ed25519, Hex(C)};
                                    #{<<"p256_pub">> := C} -> {ecdsa_p256, Hex(C)} end,
              pq => Hex(maps:get(<<"ml_dsa_65_pub">>, K))} || _ := K <- Keys],
    [begin
         #{<<"statement">> := St, <<"classical_sig">> := CS, <<"ml_dsa_sig">> := QS} = C,
         [Tag | Fields] = binary:split(St, <<"|">>, [global]),
         Sigs = #{classical => Hex(CS), pq => Hex(QS)},
         ?assert(lists:member(ok, [eagent_sig:verify(Tag, Fields, P, Sigs) || P <- Pubs]))
     end || C <- Cases].
