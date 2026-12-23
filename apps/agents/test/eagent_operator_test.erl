-module(eagent_operator_test).
-include_lib("eunit/include/eunit.hrl").

%% The operator's tool (tools/operator/operator.sh), end to end: an operator
%% whose classical key is a P-256 PEM (as an FVLLMP owner's), with an ML-DSA-65
%% half from averato-pq-sign, signs its acceptance and a grant to an eagent
%% instance; with eagent's own statements the bundle is admitted by the shared
%% verifier. Test keys and passphrases only. Skipped, saying so, where
%% averato_pq is not built (native/build.sh).

-define(V1, "9ec14806151afae3aa51a8861ca4788cfe39727d32c22fab8d1f92f30daae3eb").

root() ->
    D = filename:join(code:lib_dir(agents), "../../../.."),
    case filelib:is_regular(filename:join(D, "tools/operator/operator.sh")) of true -> D; false -> "." end.

%% averato_pq (the Averato team's library) is not part of eagent (2026-12-17): its tests run only where it is
%% installed, the module as well as its built files; files left from an old build are not enough.
built() -> code:which(averato_pq) =/= non_existing andalso built_files().

built_files() ->
    P = code:priv_dir(agents),
    lists:all(fun(F) -> filelib:is_regular(filename:join(P, F)) end,
              ["averato-pq-keyd", "averato-pq-sign", "libaverato_pq_nif.so"]).

operator_test_() ->
    case built() of
        false -> ?debugMsg("SKIPPED: averato_pq is not built (native/build.sh)"), [];
        true ->
            {setup,
             fun() ->
                 T = "/tmp/eagent-op-test-" ++ integer_to_list(erlang:unique_integer([positive])),
                 ok = filelib:ensure_path(T),
                 application:set_env(agents, pq_backend, eagent_pq_averato),
                 {ok, _} = eagent_keyd:start_link(#{dir => T ++ "/keys", socket => T ++ ".sock"}),
                 T
             end,
             fun(T) -> eagent_keyd:stop(), application:unset_env(agents, pq_backend), os:cmd("rm -rf " ++ T) end,
             fun(T) -> [{timeout, 120, {"an owner-operator's grant, admitted", fun() -> admitted(T) end}},
                        {timeout, 120, {"membership kept, the bundle and the connection proof", fun() -> stored(T) end}},
                        {timeout, 120, {"the operator's feed (offline) and a witness's delegation", fun() -> feed(T) end}}] end}
    end.

sh(T, Cmd) ->
    Env = "EAGENT_OPERATOR_DIR=" ++ T ++ "/op AVERATO_PQ_SIGN=" ++ filename:join(code:priv_dir(agents), "averato-pq-sign")
          ++ " AVERATO_PQ_PASSPHRASE_FILE=" ++ T ++ "/pass OPERATOR_P256_PASSIN=pass:test-p256 ",
    os:cmd(Env ++ "bash " ++ root() ++ "/tools/operator/operator.sh " ++ Cmd ++ " 2>&1").

read_json(F) -> {ok, B} = file:read_file(F), json:decode(B).

admitted(T) ->
    ok = file:write_file(T ++ "/pass", <<"test-only">>),
    _ = os:cmd("openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -aes-256-cbc -pass pass:test-p256 -out "
               ++ T ++ "/owner.key 2>/dev/null"),
    _ = sh(T, "init \"Test Owner\" --p256 " ++ T ++ "/owner.key"),
    #{<<"id">> := OpId} = Op = read_json(T ++ "/op/operator.json"),
    {ok, AgPub, _} = eagent_membership:instance_key(<<"demo-owned">>),
    AgentId = eagent_sig:id(AgPub),
    Terms = T ++ "/terms.json",
    ok = file:write_file(Terms, json:encode(#{<<"class">> => <<"owner-agent">>, <<"scopes">> => [<<"dm">>, <<"a2a:serve">>],
                                              <<"max_delegation_depth">> => 3, <<"approvers">> => [],
                                              <<"operator_accepts">> => <<?V1>>})),
    _ = sh(T, "accept " ?V1),
    _ = sh(T, "grant " ++ binary_to_list(AgentId) ++ " " ++ Terms ++ " 30"),
    [AccF] = filelib:wildcard(T ++ "/op/acceptance-*.json"),
    [GrantF] = filelib:wildcard(T ++ "/op/grant-*.json"),
    OpAcc = read_json(AccF), Grant = read_json(GrantF),
    %% an attestation issuer (here a test key in the key process) and the agent's own statements
    {ok, IsPub, IsPriv} = eagent_sig:keygen(ed25519, <<"issuer-op-test">>),
    Now = erlang:system_time(second),
    TT = fun(S) -> list_to_binary(calendar:system_time_to_rfc3339(Now + S, [{offset, "Z"}])) end,
    {ok, Att} = eagent_membership:attestation({IsPub, IsPriv}, OpId, <<"Test Owner">>, <<"fvllmp-owner">>, TT(-60), TT(86400), #{}),
    {ok, AgAcc} = eagent_membership:agent_acceptance(<<"demo-owned">>, <<?V1>>, OpId, TT(-30)),
    Operator = maps:with([<<"classical">>, <<"classical_pub">>, <<"ml_dsa_pub">>], Op),
    {ok, B} = eagent_membership:bundle(<<"demo-owned">>,
                                       #{grant => Grant, operator => Operator#{<<"id">> => OpId, <<"acceptances">> => [OpAcc]},
                                         attestations => [Att], acceptances => [AgAcc]}),
    Policy = #{<<"now">> => TT(0), <<"charters">> => [<<?V1>>], <<"issuers">> => [eagent_sig:id(IsPub)],
               <<"governance">> => [], <<"required_feeds">> => [], <<"feeds">> => [], <<"privileged">> => false},
    ?assertMatch({ok, _}, averato_pq:check_bundle(B, Policy)),
    %% and the operator is the P-256 + ML-DSA-65 identity
    ?assertEqual(<<"ecdsa-p256">>, maps:get(<<"classical">>, Op)).

%% eagent_membership:store/2, current/1 and channel_proof/4: the operator's
%% parts (from the tool) checked and kept; the bundle assembled, with the
%% agent's acceptance and node delegation and the feeds, admitted; refusals.
stored(T) ->
    os:putenv("AGENTS_DATA_DIR", T ++ "/data"),
    #{<<"id">> := OpId} = Op = read_json(T ++ "/op/operator.json"),
    {ok, AgPub, _} = eagent_membership:instance_key(<<"demo-kept">>),
    AgentId = eagent_sig:id(AgPub),
    Terms = T ++ "/terms2.json",
    ok = file:write_file(Terms, json:encode(#{<<"class">> => <<"owner-agent">>, <<"scopes">> => [<<"dm">>],
                                              <<"max_delegation_depth">> => 3,
                                              <<"approvers">> => [<<"did:fvllmp:a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1">>],
                                              <<"operator_accepts">> => <<?V1>>})),
    [_ | _] = lists:reverse(lists:sort(filelib:wildcard(T ++ "/op/grant-*.json"))),
    _ = sh(T, "grant " ++ binary_to_list(AgentId) ++ " " ++ Terms ++ " 30"),
    G = hd([read_json(F) || F <- lists:reverse(lists:sort(filelib:wildcard(T ++ "/op/grant-*.json"))),
                           binary:match(maps:get(<<"statement">>, read_json(F)), AgentId) =/= nomatch]),
    [AccF] = filelib:wildcard(T ++ "/op/acceptance-*.json"),
    {ok, IsPub, IsPriv} = eagent_sig:keygen(ed25519, <<"issuer-kept">>),
    Now = erlang:system_time(second),
    TT = fun(S) -> list_to_binary(calendar:system_time_to_rfc3339(Now + S, [{offset, "Z"}])) end,
    {ok, Att} = eagent_membership:attestation({IsPub, IsPriv}, OpId, <<"Test Owner">>, <<"fvllmp-owner">>, TT(-60), TT(86400), #{}),
    Operator = (maps:with([<<"id">>, <<"classical">>, <<"classical_pub">>, <<"ml_dsa_pub">>], Op))#{<<"acceptances">> => [read_json(AccF)]},
    Feeds = #{OpId => [<<"http://127.0.0.1:8790/feeds/", (eagent_membership:id_hash(OpId))/binary>>]},
    Parts = #{<<"grant">> => G, <<"operator">> => Operator, <<"attestations">> => [Att], <<"feeds">> => Feeds},
    %% refused: for another agent, terms changed after signing, no acceptance
    {ok, OtherPub, _} = eagent_membership:instance_key(<<"demo-other">>),
    ?assertMatch({error, _}, eagent_membership:store(<<"demo-other">>, Parts)),
    _ = OtherPub,
    Body = maps:get(<<"body">>, G),
    ?assertEqual({error, grant_terms_hash},
                 eagent_membership:store(<<"demo-kept">>, Parts#{<<"grant">> := G#{<<"body">> := Body#{<<"scopes">> := [<<"dm">>, <<"market:buy">>]}}})),
    ?assertMatch({error, _}, eagent_membership:store(<<"demo-kept">>, Parts#{<<"operator">> := Operator#{<<"acceptances">> := []}})),
    ?assertEqual(none, eagent_membership:current(<<"demo-kept">>)),
    %% kept, then the bundle
    ok = eagent_membership:store(<<"demo-kept">>, Parts),
    {ok, B} = eagent_membership:current(<<"demo-kept">>),
    ?assertEqual(<<"fvllmp-bundle/0.2">>, maps:get(<<"format">>, B)),
    ?assertEqual(Feeds, maps:get(<<"feeds">>, B)),
    [_] = maps:get(<<"acceptances">>, B),
    [Del] = maps:get(<<"delegations">>, B),
    Policy = #{<<"now">> => TT(0), <<"charters">> => [<<?V1>>], <<"issuers">> => [eagent_sig:id(IsPub)],
               <<"governance">> => [], <<"required_feeds">> => [], <<"feeds">> => [], <<"privileged">> => false},
    {ok, #{<<"nodes">> := [_]}} = averato_pq:check_bundle(B, Policy),
    %% the agent's own statements are kept: the same ones next time
    {ok, B2} = eagent_membership:current(<<"demo-kept">>),
    ?assertEqual([Del], maps:get(<<"delegations">>, B2)),
    %% who may decide its signed proposals: the operator and the terms' approvers
    ?assertEqual({ok, lists:usort([OpId, <<"did:fvllmp:a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1">>])},
                 eagent_membership:approvers(<<"demo-kept">>)),
    ?assertEqual(none, eagent_membership:approvers(<<"demo-other">>)),
    %% the published profile (D1): only what the owner chose; refused when bad
    ?assertEqual(none, eagent_membership:publication(<<"demo-kept">>)),
    ?assertEqual({error, name_required}, eagent_membership:set_public_profile(<<"demo-kept">>, #{<<"title">> => <<"x">>})),
    ?assertEqual({error, bad_messenger}, eagent_membership:set_public_profile(<<"demo-kept">>,
                     #{<<"name">> => <<"A">>, <<"messenger">> => #{<<"url">> => <<"http://plain">>, <<"agent">> => <<"a">>}})),
    ?assertEqual({error, not_a_member}, eagent_membership:set_public_profile(<<"demo-other">>, #{<<"name">> => <<"A">>})),
    PP = #{<<"name">> => <<"Kept assistant">>, <<"title">> => <<"A test agent">>, <<"description">> => <<"Answers questions about pumps.">>,
           <<"skills">> => [<<"pumps">>, <<"maintenance">>], <<"instructions">> => <<"never published">>},
    ok = eagent_membership:set_public_profile(<<"demo-kept">>, PP),
    {ok, PubB} = eagent_membership:current(<<"demo-kept">>),
    ?assertEqual(maps:remove(<<"instructions">>, PP), maps:get(<<"profile">>, PubB)),
    {ok, Pn} = eagent_membership:publication(<<"demo-kept">>),
    #{<<"format">> := <<"fvllmp-profile/0.1">>, <<"bundle">> := PnB, <<"profile">> := PnI, <<"agent_hash">> := AH} = Pn,
    {ok, AgentId, [AgentId, PSha, _]} = eagent_proposals:check_item(PnI, <<"fvllmp-profile">>),
    ?assertEqual(eagent_jcs:sha256_hex(PnB), PSha),
    ?assertEqual(<<"did:fvllmp:", AH/binary>>, AgentId),
    %% kept across a new grant from the operator
    ok = eagent_membership:store(<<"demo-kept">>, Parts),
    ?assertEqual({ok, maps:remove(<<"instructions">>, PP)}, eagent_membership:public_profile(<<"demo-kept">>)),
    published_to_index(T, Pn),
    %% the connection proof
    {ok, Proof} = eagent_membership:channel_proof(<<"demo-kept">>, <<"7e57e57e-0000-4000-8000-000000000001">>,
                                                  <<"AA:BB:CC:DD:EE:FF:00:11:22:33">>, <<"11:22:33:44:55:66:77:88:99:AA">>),
    {ok, AgentId, [AgentId, AgentId, <<"7e57e57e-0000-4000-8000-000000000001">>, _, _, _]} =
        eagent_proposals:check_item(Proof, <<"fvllmp-agent-channel">>),
    ?assertMatch({error, bad_connection_fields},
                 eagent_membership:channel_proof(<<"demo-kept">>, <<"a|b">>, <<"AA:BB:CC:DD:EE:FF:00:11">>, <<"AA:BB:CC:DD:EE:FF:00:11">>)),
    os:unsetenv("AGENTS_DATA_DIR").

%% The publication, put to Averato's own index (averato_pq_mirror, D1): kept,
%% found by a word of its skills, served whole; another bundle under the same
%% profile is refused. Skipped when the mirror isn't built.
published_to_index(T, Pn) ->
    Bin = filename:join(code:lib_dir(agents), "../../../../native/averato_pq/target/release/averato_pq_mirror"),
    case filelib:is_regular(Bin) of
        false -> ?debugMsg("SKIPPED: the index (mirror) is not built (native/build.sh)");
        true ->
            {ok, _} = application:ensure_all_started(inets),
            Addr = "127.0.0.1:" ++ integer_to_list(20000 + rand:uniform(20000)),
            Url = "http://" ++ Addr,
            Port = open_port({spawn_executable, Bin}, [{args, [T ++ "/index", Addr]}, exit_status, stderr_to_stdout]),
            try
                ok = up(Url ++ "/profiles?q=x", 50),
                #{<<"agent_hash">> := AH} = Pn,
                Put = fun(Body) ->
                          {ok, {{_, C, _}, _, B}} = httpc:request(put, {Url ++ "/profiles/" ++ binary_to_list(AH), [], "application/json",
                                                                        json:encode(maps:remove(<<"agent_hash">>, Body))}, [], [{body_format, binary}]),
                          {C, B}
                      end,
                {201, _} = Put(Pn),
                {ok, {{_, 200, _}, _, Found}} = httpc:request(get, {Url ++ "/profiles?q=maintenance&limit=5", []}, [], [{body_format, binary}]),
                #{<<"profiles">> := [#{<<"profile">> := Got}]} = json:decode(Found),
                ?assertEqual(maps:get(<<"profile">>, Pn), Got),
                {ok, {{_, 200, _}, _, One}} = httpc:request(get, {Url ++ "/profiles/" ++ binary_to_list(AH), []}, [], [{body_format, binary}]),
                ?assertEqual(maps:get(<<"bundle">>, Pn), maps:get(<<"bundle">>, json:decode(One))),
                %% the same signed profile with a changed bundle: refused
                B2 = (maps:get(<<"bundle">>, Pn))#{<<"profile">> => #{<<"name">> => <<"Someone else">>}},
                {C2, _} = Put(Pn#{<<"bundle">> := B2}),
                ?assert(C2 >= 400)
            after
                catch port_close(Port)
            end
    end.

up(_, 0) -> error(index_not_up);
up(U, N) ->
    case httpc:request(get, {U, []}, [{timeout, 500}], []) of
        {ok, {{_, 200, _}, _, _}} -> ok;
        _ -> timer:sleep(100), up(U, N - 1)
    end.

%% operator.sh feed and freshness: the feed's versions check and extend each
%% other (as eagent_revocations takes them), a revocation entry kept; the
%% delegation to a witness is the operator's; bad arguments refused.
feed(T) ->
    #{<<"id">> := OpId} = read_json(T ++ "/op/operator.json"),
    _ = sh(T, "feed 90"),
    F1 = read_json(T ++ "/op/feed-1.json"),
    {ok, #{seq := 1, issuer := OpId, entries := []} = V1} = eagent_revocations:check_feed(F1),
    _ = sh(T, "feed 30 did:fvllmp:" ++ lists:duplicate(64, $a) ++ " grant superseded"),
    F2 = read_json(T ++ "/op/feed-2.json"),
    {ok, #{seq := 2, entries := [{_, <<"grant">>}]} = V2} = eagent_revocations:check_feed(F2),
    ?assert(eagent_revocations:extends(V1, V2)),
    _ = sh(T, "feed 30"),
    {ok, #{seq := 3, entries := [_]} = V3} = eagent_revocations:check_feed(read_json(T ++ "/op/feed-3.json")),
    ?assert(eagent_revocations:extends(V2, V3)),
    ?assertNotEqual(nomatch, string:find(sh(T, "feed 91"), "1 to 90")),
    ?assertNotEqual(nomatch, string:find(sh(T, "feed 30 x grant forgot"), "reason")),
    W = "did:fvllmp:" ++ lists:duplicate(64, $b),
    _ = sh(T, "freshness " ++ W ++ " 30"),
    [DF] = filelib:wildcard(T ++ "/op/freshness-*.json"),
    {ok, OpId, [OpId, Wb, _, _]} = eagent_proposals:check_item(read_json(DF), <<"fvllmp-feed-freshness">>),
    ?assertEqual(list_to_binary(W), Wb),
    %% the delegation kept with a member's membership, for the companion (2.3 §8.5)
    published(T, OpId),
    os:putenv("AGENTS_DATA_DIR", T ++ "/data"),      %% demo-kept's membership (stored/1)
    Del = read_json(DF),
    Mir = [<<"https://mirror.example/agent-network">>],
    ok = eagent_membership:set_witness(<<"demo-kept">>, #{<<"delegation">> => Del, <<"mirrors">> => Mir}),
    ?assertEqual({ok, #{<<"delegation">> => Del, <<"mirrors">> => Mir}}, eagent_membership:witness(<<"demo-kept">>)),
    ?assertEqual({error, bad_mirrors}, eagent_membership:set_witness(<<"demo-kept">>, #{<<"delegation">> => Del,
                                                                                       <<"mirrors">> => [<<"http://plain">>]})),
    ?assertEqual({error, not_a_member}, eagent_membership:set_witness(<<"nobody-here">>, #{<<"delegation">> => Del, <<"mirrors">> => Mir})),
    ?assertMatch({error, {delegation, _}}, eagent_membership:set_witness(<<"demo-kept">>,
                     #{<<"delegation">> => Del#{<<"statement">> => <<"fvllmp-feed-freshness|x">>}, <<"mirrors">> => Mir})),
    os:unsetenv("AGENTS_DATA_DIR"),
    ?assertNotEqual(nomatch, string:find(sh(T, "freshness " ++ W ++ " 31"), "1 to 30")),
    ?assertNotEqual(nomatch, string:find(sh(T, "freshness " ++ binary_to_list(OpId) ++ " 30"), "own witness")),
    %% a buyer's budget goes in "market": {"budget": ...} (market formats v0.2 §4)
    Agent = "did:fvllmp:" ++ lists:duplicate(64, $c),
    Grant = fun(Terms) -> ok = file:write_file(T ++ "/mt.json", json:encode(Terms)), sh(T, "grant " ++ Agent ++ " " ++ T ++ "/mt.json 30") end,
    Base = #{<<"class">> => <<"owner-agent">>, <<"scopes">> => [<<"market:buy">>], <<"operator_accepts">> => <<?V1>>},
    B = #{<<"per_purchase">> => <<"5000000">>, <<"per_period">> => <<"20000000">>, <<"period_days">> => 30, <<"categories">> => [<<"food">>]},
    ?assertNotEqual(nomatch, string:find(Grant(Base), "needs a budget")),
    ?assertNotEqual(nomatch, string:find(Grant(Base#{<<"budget">> => B}), "goes in")),
    ?assertNotEqual(nomatch, string:find(Grant(Base#{<<"market">> => #{<<"budget">> => B#{<<"per_period">> => 5}}}), "string of digits")),
    ?assertNotEqual(nomatch, string:find(Grant(Base#{<<"market">> => #{<<"budget">> => B}}), "granted to")).

%% operator.sh publish: the newest feed put to a mirror (averato_pq_mirror),
%% which then serves it; an unreachable mirror is reported, not hidden.
published(T, OpId) ->
    Bin = filename:join(code:lib_dir(agents), "../../../../native/averato_pq/target/release/averato_pq_mirror"),
    case filelib:is_regular(Bin) of
        false -> ?debugMsg("SKIPPED: the mirror is not built (native/build.sh)");
        true ->
            Addr = "127.0.0.1:" ++ integer_to_list(20000 + rand:uniform(20000)),
            Port = open_port({spawn_executable, Bin}, [{args, [T ++ "/pubmirror", Addr]}, exit_status, stderr_to_stdout]),
            try
                ok = up("http://" ++ Addr ++ "/feeds", 50),
                Out = sh(T, "publish http://" ++ Addr ++ " http://127.0.0.1:1"),
                ?assertNotEqual(nomatch, string:find(Out, "feed version 3 on http://" ++ Addr)),
                ?assertNotEqual(nomatch, string:find(Out, "127.0.0.1:1 refused or unreachable")),
                {ok, {{_, 200, _}, _, B}} = httpc:request(get, {"http://" ++ Addr ++ "/feeds/" ++ binary_to_list(eagent_membership:id_hash(OpId)), []},
                                                          [], [{body_format, binary}]),
                {ok, #{seq := 3}} = eagent_revocations:check_feed(json:decode(B))
            after
                catch port_close(Port)
            end
    end.
