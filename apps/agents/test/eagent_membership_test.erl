-module(eagent_membership_test).
-include_lib("eunit/include/eunit.hrl").

%% Membership bundles (formats v0.1 §2), checked with the verifier shared with
%% the Averato team (averato_pq:check_bundle/2): its own acceptance cases, our
%% JCS against its hashes, and bundles made by eagent, admitted by it.
%% Skipped, saying so, where averato_pq is not built (native/build.sh).

-define(V1, <<"9ec14806151afae3aa51a8861ca4788cfe39727d32c22fab8d1f92f30daae3eb">>).

%% averato_pq (the Averato team's library) is not part of eagent (2026-12-17): its tests run only where it is
%% installed, the module as well as its built files; files left from an old build are not enough.
built() -> code:which(averato_pq) =/= non_existing andalso built_files().

built_files() ->
    P = code:priv_dir(agents),
    filelib:is_regular(filename:join(P, "averato-pq-keyd"))
        andalso filelib:is_regular(filename:join(P, "libaverato_pq_nif.so")).

fixture() ->
    D = filename:join(code:lib_dir(agents), "../../../../apps/agents/test/fixtures"),
    Dir = case filelib:is_dir(D) of true -> D; false -> "apps/agents/test/fixtures" end,
    {ok, J} = file:read_file(filename:join(Dir, "averato-membership-v0.1.json")),
    json:decode(J).

%% JCS needs no native parts.
jcs_test() ->
    ?assertEqual(<<"{\"a\":[1,true,null],\"b\":\"x\\\"y\\n\"}">>,
                 eagent_jcs:encode(#{<<"b">> => <<"x\"y\n">>, <<"a">> => [1, true, null]})),
    %% keys in UTF-16 code-unit order, not UTF-8 byte order: U+1F600 (UTF-16 D83D DE00) sorts before
    %% U+FB01 (FB01), though its UTF-8 bytes (F0 ...) sort after FB01's (EF ...)
    ?assertEqual(<<"{\"z\":1,\"\x{1F600}\":2,\"\x{FB01}\":3}"/utf8>>,
                 eagent_jcs:encode(#{<<"\x{FB01}"/utf8>> => 3, <<"z">> => 1, <<"\x{1F600}"/utf8>> => 2})),
    ?assertError({jcs_float_refused, _}, eagent_jcs:encode(#{<<"x">> => 1.5})),
    %% the Averato vectors' grant terms hash to the hash its statement signs (their test data,
    %% kept out of the published tree: skipped without it)
    case catch fixture() of
        #{<<"cases">> := [#{<<"bundle">> := #{<<"grant">> := G}} | _]} ->
            [_, _, _, TermsHash | _] = binary:split(maps:get(<<"statement">>, G), <<"|">>, [global]),
            ?assertEqual(TermsHash, eagent_jcs:sha256_hex(maps:get(<<"body">>, G)));
        _ -> ?debugMsg("SKIPPED: averato-membership-v0.1.json is not here (kept out of the published tree)")
    end.

membership_test_() ->
    case built() of
        false -> ?debugMsg("SKIPPED: averato_pq is not built (native/build.sh)"), [];
        true ->
            {setup,
             fun() ->
                 Dir = "/tmp/eagent-membership-test-" ++ integer_to_list(erlang:unique_integer([positive])),
                 application:set_env(agents, pq_backend, eagent_pq_averato),
                 {ok, _} = eagent_keyd:start_link(#{dir => Dir ++ "/keys", socket => Dir ++ ".sock"}),
                 Dir
             end,
             fun(Dir) -> eagent_keyd:stop(), application:unset_env(agents, pq_backend), os:cmd("rm -rf " ++ Dir) end,
             fun(_) ->
                 [{"Averato's 14 acceptance cases", fun averato_cases/0},
                  {"a bundle made by eagent is admitted", fun eagent_bundle/0},
                  {"eagent's bundle, tampered or incomplete, is refused", fun eagent_bundle_refused/0}]
             end}
    end.

averato_cases() ->
    #{<<"policy">> := P, <<"cases">> := Cases} = fixture(),
    ?assertEqual(14, length(Cases)),
    [begin
         Got = case averato_pq:check_bundle(Bu, P#{<<"feeds">> => F, <<"privileged">> => Pr}) of
                   {ok, #{<<"nodes">> := Ns}} ->
                       case binary:match(E, <<"nodes=">>) of
                           nomatch -> <<"admitted">>;
                           _ -> iolist_to_binary(["admitted:nodes=", integer_to_list(length(Ns))])
                       end;
                   {error, R} -> R
               end,
         ?assertEqual({N, E}, {N, Got})
     end || #{<<"name">> := N, <<"bundle">> := Bu, <<"feeds">> := F, <<"privileged">> := Pr, <<"expect">> := E} <- Cases].

%% Times around "now" (the verifier's policy carries now).
t(Secs) -> list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second) + Secs, [{offset, "Z"}])).

make(InstanceId, OpAlg) ->
    {ok, OpPub, OpPriv} = eagent_sig:keygen(OpAlg, <<"op-", InstanceId/binary>>),
    {ok, IsPub, IsPriv} = eagent_sig:keygen(ed25519, <<"issuer-", InstanceId/binary>>),
    {ok, AgPub, _} = eagent_membership:instance_key(InstanceId),
    {ok, NodePub, _} = eagent_membership:node_key(),
    OpId = eagent_sig:id(OpPub),
    AgentId = eagent_sig:id(AgPub),
    Terms = #{<<"class">> => <<"owner-agent">>, <<"scopes">> => [<<"dm">>, <<"a2a:serve">>, <<"a2a:call">>],
              <<"max_delegation_depth">> => 3, <<"operator_accepts">> => ?V1},
    {ok, Grant} = eagent_membership:grant({OpPub, OpPriv}, AgentId, Terms, t(-3600), t(30 * 86400), #{}),
    {ok, OpAcc} = eagent_membership:operator_acceptance({OpPub, OpPriv}, ?V1, t(-3600), <<"Test Operator">>, #{}),
    {ok, Att} = eagent_membership:attestation({IsPub, IsPriv}, OpId, <<"Test Operator">>, <<"fvllmp-owner">>,
                                              t(-3600), t(300 * 86400), #{}),
    {ok, AgAcc} = eagent_membership:agent_acceptance(InstanceId, ?V1, OpId, t(-60)),
    {ok, Del} = eagent_membership:delegation(InstanceId, eagent_sig:id(NodePub), t(-60), t(30 * 86400)),
    {ok, B} = eagent_membership:bundle(InstanceId, #{grant => Grant, operator => eagent_membership:operator(OpPub, [OpAcc]),
                                                     attestations => [Att], acceptances => [AgAcc],
                                                     delegations => [Del], profile => #{<<"name">> => InstanceId}}),
    Policy = #{<<"now">> => t(0), <<"charters">> => [?V1], <<"issuers">> => [eagent_sig:id(IsPub)],
               <<"governance">> => [], <<"required_feeds">> => [], <<"feeds">> => [], <<"privileged">> => false},
    {B, Policy}.

eagent_bundle() ->
    [begin
         {B, Policy} = make(Id, Alg),
         {ok, #{<<"nodes">> := Nodes}} = averato_pq:check_bundle(B, Policy),
         ?assertEqual(1, length(Nodes))
     end || {Id, Alg} <- [{<<"demo-pump">>, ed25519}, {<<"demo-valve">>, ecdsa_p256}]].

eagent_bundle_refused() ->
    {B, Policy} = make(<<"demo-tamper">>, ed25519),
    #{<<"grant">> := G} = B,
    %% the grant's terms widened after signing
    Body = maps:get(<<"body">>, G),
    Wider = B#{<<"grant">> := G#{<<"body">> := Body#{<<"scopes">> := [<<"market:buy">> | maps:get(<<"scopes">>, Body)]}}},
    ?assertMatch({error, _}, averato_pq:check_bundle(Wider, Policy)),
    %% no agent acceptance
    ?assertMatch({error, _}, averato_pq:check_bundle(B#{<<"acceptances">> := []}, Policy)),
    %% an issuer the verifier doesn't accept
    ?assertMatch({error, _}, averato_pq:check_bundle(B, Policy#{<<"issuers">> := []})),
    %% the Charter version the verifier knows isn't the one accepted
    ?assertMatch({error, _}, averato_pq:check_bundle(B, Policy#{<<"charters">> := [binary:copy(<<"0">>, 64)]})).
