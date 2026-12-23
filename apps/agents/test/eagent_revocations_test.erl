-module(eagent_revocations_test).
-include_lib("eunit/include/eunit.hrl").

%% Revocation feeds (formats v0.1 §3): made by the key process, checked and
%% kept by eagent_revocations (append-only, across restarts), fetched from the
%% Averato team's mirror, and used by the shared membership check. Skipped,
%% saying so, where averato_pq is not built (native/build.sh).

-define(V1, <<"9ec14806151afae3aa51a8861ca4788cfe39727d32c22fab8d1f92f30daae3eb">>).

priv(F) -> filename:join(code:priv_dir(agents), F).
mirror_bin() ->
    D = filename:join(code:lib_dir(agents), "../../../../native/averato_pq/target/release/averato_pq_mirror"),
    case filelib:is_regular(D) of true -> D; false -> "native/averato_pq/target/release/averato_pq_mirror" end.

%% averato_pq (the Averato team's library) is not part of eagent (2026-12-17): its tests run only where it is
%% installed, the module as well as its built files; files left from an old build are not enough.
built() -> code:which(averato_pq) =/= non_existing andalso built_files().

built_files() -> filelib:is_regular(priv("averato-pq-keyd")) andalso filelib:is_regular(priv("libaverato_pq_nif.so")).

revocations_test_() ->
    case built() of
        false -> ?debugMsg("SKIPPED: averato_pq is not built (native/build.sh)"), [];
        true ->
            {setup,
             fun() ->
                 Dir = "/tmp/eagent-rev-test-" ++ integer_to_list(erlang:unique_integer([positive])),
                 application:set_env(agents, pq_backend, eagent_pq_averato),
                 {ok, _} = application:ensure_all_started(inets),
                 {ok, _} = eagent_keyd:start_link(#{dir => Dir ++ "/keys", socket => Dir ++ ".sock"}),
                 {ok, _} = eagent_revocations:start_link(#{dir => Dir ++ "/feeds", mirrors => []}),
                 Dir
             end,
             fun(Dir) ->
                 catch eagent_revocations:stop(), eagent_keyd:stop(),
                 application:unset_env(agents, pq_backend), os:cmd("rm -rf " ++ Dir)
             end,
             fun(Dir) ->
                 [{"the chain: newer versions only, every entry kept", fun chain/0},
                  {"forged or edited feeds are refused", fun forged/0},
                  {"no rollback after a restart", fun() -> restart(Dir) end},
                  {timeout, 60, {"from the Averato mirror to the membership check", fun() -> with_mirror(Dir) end}}]
             end}
    end.

feed(Key, Add) ->
    {ok, F} = eagent_keyd:feed(Key, Add, 900), F.

issuer(Name) ->
    {ok, Pub, _} = eagent_sig:keygen(ed25519, Name), eagent_sig:id(Pub).

chain() ->
    _ = issuer(<<"op-chain">>),
    V1 = feed(<<"op-chain">>, [#{subject => <<"did:fvllmp:aa">>, kind => <<"membership">>, reason => <<"ended">>}]),
    V2 = feed(<<"op-chain">>, [#{subject => <<"did:fvllmp:bb">>, kind => <<"grant">>, reason => <<"superseded">>}]),
    V3 = feed(<<"op-chain">>, []),
    {ok, F1} = eagent_revocations:check_feed(V1),
    {ok, F2} = eagent_revocations:check_feed(V2),
    {ok, F3} = eagent_revocations:check_feed(V3),
    ?assertEqual([1, 2, 3], [maps:get(seq, F) || F <- [F1, F2, F3]]),
    ?assert(eagent_revocations:extends(F1, F2)),
    ?assertNot(eagent_revocations:extends(F2, F1)),
    ?assert(eagent_revocations:extends(F1, F3)),
    ok = eagent_revocations:offer(V2),
    ?assertEqual({error, does_not_extend}, eagent_revocations:offer(V1)),
    ok = eagent_revocations:offer(V3),
    ok = eagent_revocations:offer(V3),
    ?assertEqual(V3, eagent_revocations:held(maps:get(issuer, F3))).

forged() ->
    _ = issuer(<<"op-forge">>),
    V1 = feed(<<"op-forge">>, [#{subject => <<"did:fvllmp:cc">>, kind => <<"membership">>, reason => <<"ended">>}]),
    #{<<"body">> := B} = V1,
    %% an entry dropped from the body: its hash no longer matches the statement
    ?assertMatch({error, _}, eagent_revocations:offer(V1#{<<"body">> := B#{<<"entries">> := []}})),
    %% another signer claimed
    ?assertMatch({error, _}, eagent_revocations:offer(V1#{<<"signer">> := <<"did:fvllmp:00">>})),
    %% a signature broken
    <<X, R/binary>> = base64:decode(maps:get(<<"ml_dsa_sig">>, V1)),
    ?assertMatch({error, _}, eagent_revocations:offer(V1#{<<"ml_dsa_sig">> := base64:encode(<<(X bxor 1), R/binary>>)})),
    ok = eagent_revocations:offer(V1).

restart(Dir) ->
    Is = issuer(<<"op-restart">>),
    V1 = feed(<<"op-restart">>, []),
    V2 = feed(<<"op-restart">>, [#{subject => <<"did:fvllmp:dd">>, kind => <<"key">>, reason => <<"compromised">>}]),
    ok = eagent_revocations:offer(V2),
    eagent_revocations:stop(),
    {ok, _} = eagent_revocations:start_link(#{dir => Dir ++ "/feeds", mirrors => []}),
    ?assertEqual(V2, eagent_revocations:held(Is)),
    ?assertEqual({error, does_not_extend}, eagent_revocations:offer(V1)).

t(Secs) -> list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second) + Secs, [{offset, "Z"}])).

with_mirror(Dir) ->
    case filelib:is_regular(mirror_bin()) of
        false -> ?debugMsg("SKIPPED: the mirror is not built (native/build.sh)");
        true -> with_mirror_(Dir)
    end.

with_mirror_(Dir) ->
    Port = 20000 + rand:uniform(20000),
    Addr = "127.0.0.1:" ++ integer_to_list(Port),
    Url = <<"http://", (list_to_binary(Addr))/binary>>,
    M = open_port({spawn_executable, mirror_bin()}, [{args, [Dir ++ "/mirror", Addr]}, exit_status, stderr_to_stdout]),
    try
        ok = wait_up(binary_to_list(Url) ++ "/feeds", 50),
        %% an operator, its agent and a bundle (as eagent_membership_test)
        {ok, OpPub, OpPriv} = eagent_sig:keygen(ed25519, <<"op-mirror">>),
        {ok, IsPub, IsPriv} = eagent_sig:keygen(ed25519, <<"issuer-mirror">>),
        {ok, AgPub, _} = eagent_membership:instance_key(<<"demo-revoked">>),
        OpId = eagent_sig:id(OpPub), AgentId = eagent_sig:id(AgPub),
        Terms = #{<<"class">> => <<"owner-agent">>, <<"scopes">> => [<<"a2a:call">>], <<"max_delegation_depth">> => 3,
                  <<"operator_accepts">> => ?V1},
        {ok, G} = eagent_membership:grant({OpPub, OpPriv}, AgentId, Terms, t(-3600), t(86400), #{}),
        {ok, OA} = eagent_membership:operator_acceptance({OpPub, OpPriv}, ?V1, t(-3600), <<"Op">>, #{}),
        {ok, At} = eagent_membership:attestation({IsPub, IsPriv}, OpId, <<"Op">>, <<"fvllmp-owner">>, t(-3600), t(86400), #{}),
        {ok, AA} = eagent_membership:agent_acceptance(<<"demo-revoked">>, ?V1, OpId, t(-60)),
        {ok, B} = eagent_membership:bundle(<<"demo-revoked">>, #{grant => G, operator => eagent_membership:operator(OpPub, [OA]),
                                                                 attestations => [At], acceptances => [AA]}),
        Policy = fun(Now, Priv) -> #{<<"now">> => Now, <<"charters">> => [?V1], <<"issuers">> => [eagent_sig:id(IsPub)],
                                     <<"governance">> => [], <<"required_feeds">> => [],
                                     <<"feeds">> => eagent_revocations:feeds(), <<"privileged">> => Priv} end,
        %% the operator publishes its (empty) feed to the mirror; eagent fetches it
        ok = put_feed(Url, OpId, feed(<<"op-mirror">>, [])),
        gen_server:call(eagent_revocations, {watch, [OpId]}),
        sys:replace_state(eagent_revocations, fun(S) -> S#{mirrors := [Url]} end),
        ok = eagent_revocations:refresh(),
        ?assertNotEqual(none, eagent_revocations:held(OpId)),
        ?assertMatch({ok, _}, averato_pq:check_bundle(B, Policy(t(0), true))),
        %% 20 minutes later the feed is too old for a privileged request, still fine for display
        ?assertEqual({error, <<"no_fresh_revocation_feed">>}, averato_pq:check_bundle(B, Policy(t(1200), true))),
        ?assertMatch({ok, _}, averato_pq:check_bundle(B, Policy(t(1200), false))),
        %% the operator revokes the agent's membership; eagent fetches it from the mirror
        ok = put_feed(Url, OpId, feed(<<"op-mirror">>, [#{subject => AgentId, kind => <<"membership">>, reason => <<"ended">>}])),
        ok = eagent_revocations:refresh(),
        ?assertMatch({error, <<"revoked:", _/binary>>}, averato_pq:check_bundle(B, Policy(t(0), true)))
    after
        case erlang:port_info(M, os_pid) of {os_pid, P} -> os:cmd("kill " ++ integer_to_list(P)); _ -> ok end,
        catch port_close(M)
    end.

wait_up(_, 0) -> {error, mirror_not_up};
wait_up(U, N) ->
    case httpc:request(get, {U, []}, [{timeout, 1000}], []) of
        {ok, {{_, 200, _}, _, _}} -> ok;
        _ -> timer:sleep(100), wait_up(U, N - 1)
    end.

put_feed(Url, Issuer, Item) ->
    U = binary_to_list(<<Url/binary, "/feeds/", (eagent_membership:id_hash(Issuer))/binary>>),
    case httpc:request(put, {U, [], "application/json", json:encode(Item)}, [{timeout, 5000}], []) of
        {ok, {{_, C, _}, _, _}} when C >= 200, C < 300 -> ok;
        Other -> {error, Other}
    end.
