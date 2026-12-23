-module(eagent_a2a_net_test).
-include_lib("eunit/include/eunit.hrl").

%% Agent to agent in the agent network (formats v0.2 §4), eagent as the
%% target: real memberships (hybrid keys in the key process, admitted by the
%% shared verifier), a session key, signed requests; what is admitted, what
%% is refused and why, and the signed receipt. Skipped, saying so, where
%% averato_pq is not built (native/build.sh).

-define(V1, <<"9ec14806151afae3aa51a8861ca4788cfe39727d32c22fab8d1f92f30daae3eb">>).

%% averato_pq (the Averato team's library) is not part of eagent (2026-12-17): its tests run only where it is
%% installed, the module as well as its built files; files left from an old build are not enough.
built() -> code:which(averato_pq) =/= non_existing andalso built_files().

built_files() ->
    P = code:priv_dir(agents),
    lists:all(fun(F) -> filelib:is_regular(filename:join(P, F)) end, ["averato-pq-keyd", "libaverato_pq_nif.so"]).

a2a_net_test_() ->
    case built() of
        false -> ?debugMsg("SKIPPED: averato_pq is not built (native/build.sh)"), [];
        true ->
            {setup, fun setup/0, fun cleanup/1,
             fun(W) -> [{timeout, 120, {N, fun() -> F(W) end}} || {N, F} <- [
                 {"a member's request: admitted, then by its bundle's hash", fun admitted/1},
                 {"refused: replay, changed body, expired, another method", fun refused/1},
                 {"refused: no a2a:call, an untrusted issuer, no bundle", fun not_members/1},
                 {"refused: a session key for another target, or not the caller's", fun sessions/1},
                 {"depth and cycles", fun depth/1},
                 {"a full hybrid request, without a session key", fun hybrid/1},
                 {"the receipt names the request and the result", fun receipt/1},
                 {"vectors for the Averato team (EAGENT_A2A_VECTORS=<file>)", fun vectors/1}]] end}
    end.

setup() ->
    T = "/tmp/eagent-a2a-net-" ++ integer_to_list(erlang:unique_integer([positive])),
    ok = filelib:ensure_path(T),
    os:putenv("AGENTS_DATA_DIR", T ++ "/data"),
    application:set_env(agents, pq_backend, eagent_pq_averato),
    {ok, _} = eagent_keyd:start_link(#{dir => T ++ "/keys", socket => T ++ ".sock"}),
    {ok, Net} = eagent_a2a_net:start_link(), unlink(Net),
    {ok, Rev} = eagent_revocations:start_link(#{dir => T ++ "/feeds", mirrors => []}), unlink(Rev),
    {ok, OpPub, OpPriv} = eagent_sig:keygen(ed25519, <<"a2a-op">>),
    {ok, IsPub, IsPriv} = eagent_sig:keygen(ed25519, <<"a2a-issuer">>),
    os:putenv("EAGENT_A2A_ISSUERS", binary_to_list(eagent_sig:id(IsPub))),
    Op = {OpPub, OpPriv}, Is = {IsPub, IsPriv},
    %% privileged: the operator's revocation feed, fresh (its key in the key process)
    {ok, Feed} = eagent_keyd:feed(<<"a2a-op">>, [], 900),
    ok = eagent_revocations:offer(Feed),
    member(<<"net-target">>, [<<"dm">>, <<"a2a:serve">>], 2, Op, Is),
    member(<<"net-caller">>, [<<"dm">>, <<"a2a:call">>], 3, Op, Is),
    member(<<"net-nocall">>, [<<"dm">>], 3, Op, Is),
    #{dir => T, target => id_of(<<"net-target">>), issuer => Is, op => Op}.

cleanup(#{dir := T}) ->
    catch gen_server:stop(eagent_a2a_net), catch eagent_revocations:stop(),
    eagent_keyd:stop(), application:unset_env(agents, pq_backend),
    os:unsetenv("AGENTS_DATA_DIR"), os:unsetenv("EAGENT_A2A_ISSUERS"), os:cmd("rm -rf " ++ T).

%% An instance made a member: the operator's grant (scopes, depth), its
%% acceptance, the issuer's attestation, kept with store/2.
member(Inst, Scopes, Depth, {OpPub, OpPriv}, {IsPub, IsPriv}) ->
    AgentId = id_of(Inst), OpId = eagent_sig:id(OpPub),
    Terms = #{<<"class">> => <<"owner-agent">>, <<"scopes">> => Scopes, <<"max_delegation_depth">> => Depth,
              <<"operator_accepts">> => ?V1},
    {ok, G} = eagent_membership:grant({OpPub, OpPriv}, AgentId, Terms, t(-3600), t(86400), #{}),
    {ok, OA} = eagent_membership:operator_acceptance({OpPub, OpPriv}, ?V1, t(-3600), <<"Op">>, #{}),
    {ok, At} = eagent_membership:attestation({IsPub, IsPriv}, OpId, <<"Op">>, <<"fvllmp-owner">>, t(-3600), t(86400), #{}),
    ok = eagent_membership:store(Inst, #{<<"grant">> => G, <<"operator">> => eagent_membership:operator(OpPub, [OA]),
                                         <<"attestations">> => [At]}).

id_of(Inst) -> {ok, P, _} = eagent_membership:instance_key(Inst), eagent_sig:id(P).

t(S) -> list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second) + S, [{offset, "Z"}])).

params(Text) ->
    #{<<"message">> => #{<<"role">> => <<"ROLE_USER">>, <<"messageId">> => uuid(),
                         <<"parts">> => [#{<<"kind">> => <<"text">>, <<"text">> => Text}]}}.

uuid() -> binary:encode_hex(crypto:strong_rand_bytes(16), lowercase).

%% A caller's session: an Ed25519 key certified by the caller's instance key.
session(Caller, Target) -> session(Caller, Target, 3600).
session(Caller, Target, Life) ->
    {SPub, SPriv} = crypto:generate_key(eddsa, ed25519),
    {ok, Pub, Priv} = eagent_membership:instance_key(Caller),
    Hex = binary:encode_hex(SPub, lowercase),
    {ok, Item} = eagent_membership:item(<<"fvllmp-a2a-session-key">>, [eagent_sig:id(Pub), Target, Hex, t(0), t(Life)], Priv, Pub),
    #{caller => eagent_sig:id(Pub), pub => Hex, priv => SPriv, item => Item}.

%% A request with a session key: params with metadata.fvllmp, as sent.
request(S, Target, Method, P, Opts) ->
    #{caller := C, pub := Hex, priv := SPriv, item := Item} = S,
    Nonce = maps:get(nonce, Opts, uuid()),
    St = iolist_to_binary(lists:join(<<"|">>, [<<"fvllmp-a2a-request">>, C, Target, Method, eagent_a2a_net:body_sha(P), Nonce,
                                                t(maps:get(expires, Opts, 300)), maps:get(parent, Opts, <<"-">>),
                                                integer_to_binary(maps:get(depth, Opts, 0))])),
    Sig = base64:encode(crypto:sign(eddsa, none, St, [SPriv, ed25519])),
    Bundle = case maps:get(bundle, Opts, full) of
                 full -> {ok, B} = eagent_membership:current(caller_inst(C)), #{<<"bundle">> => B};
                 sha -> {ok, B} = eagent_membership:current(caller_inst(C)), #{<<"bundle_sha256">> => eagent_jcs:sha256_hex(B)};
                 none -> #{}
             end,
    SessionPart = case maps:get(session_key, Opts, true) of true -> #{<<"session_key">> => Item}; false -> #{} end,
    F = maps:merge(maps:merge(Bundle, SessionPart),
                   #{<<"request">> => #{<<"statement">> => St, <<"session_key">> => Hex, <<"session_sig">> => Sig}}),
    P#{<<"metadata">> => (maps:get(<<"metadata">>, P, #{}))#{<<"fvllmp">> => F}}.

caller_inst(C) ->
    hd([I || I <- [<<"net-caller">>, <<"net-nocall">>, <<"net-target">>], id_of(I) =:= C]).

admitted(#{target := Tg}) ->
    S = session(<<"net-caller">>, Tg),
    P1 = request(S, Tg, <<"SendMessage">>, params(<<"hello">>), #{}),
    {ok, #{caller := C, depth := 0, parent := <<"-">>}} = eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>, P1),
    ?assertEqual(id_of(<<"net-caller">>), C),
    %% the same session, the bundle by its hash, no session key again
    P2 = request(S, Tg, <<"SendMessage">>, params(<<"again">>), #{bundle => sha, session_key => false}),
    {ok, _} = eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>, P2),
    %% metadata besides fvllmp stays in the body's hash
    P3 = request(S, Tg, <<"SendMessage">>, (params(<<"x">>))#{<<"metadata">> => #{<<"k">> => 1}}, #{bundle => sha}),
    {ok, _} = eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>, P3).

refused(#{target := Tg}) ->
    S = session(<<"net-caller">>, Tg),
    P = request(S, Tg, <<"SendMessage">>, params(<<"once">>), #{}),
    {ok, _} = eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>, P),
    ?assertEqual({error, <<"replayed">>}, eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>, P)),
    P2 = request(S, Tg, <<"SendMessage">>, params(<<"original">>), #{}),
    #{<<"message">> := M} = P2,
    Changed = P2#{<<"message">> := M#{<<"parts">> := [#{<<"text">> => <<"changed">>}]}},
    ?assertEqual({error, <<"body_does_not_match">>}, eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>, Changed)),
    P3 = request(S, Tg, <<"SendMessage">>, params(<<"late">>), #{expires => -120}),
    ?assertEqual({error, <<"request_expired">>}, eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>, P3)),
    P4 = request(S, Tg, <<"GetTask">>, params(<<"m">>), #{}),
    ?assertEqual({error, <<"bad_request_statement">>}, eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>, P4)),
    %% a target that isn't a member, or doesn't serve
    ?assertEqual({error, <<"target_does_not_serve">>},
                 eagent_a2a_net:admit(<<"net-caller">>, <<"SendMessage">>, request(S, Tg, <<"SendMessage">>, params(<<"y">>), #{}))),
    ?assertEqual({error, <<"target_not_a_member">>},
                 eagent_a2a_net:admit(<<"nobody">>, <<"SendMessage">>, request(S, Tg, <<"SendMessage">>, params(<<"z">>), #{}))).

not_members(#{target := Tg, issuer := {IsPub, _}}) ->
    S = session(<<"net-nocall">>, Tg),
    ?assertEqual({error, <<"not_allowed">>},
                 eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>, request(S, Tg, <<"SendMessage">>, params(<<"a">>), #{}))),
    S2 = session(<<"net-caller">>, Tg),
    ?assertEqual({error, <<"bundle_required">>},
                 eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>,
                                      request(S2, Tg, <<"SendMessage">>, params(<<"b">>), #{bundle => none}))),
    %% this node trusts another issuer only: the caller isn't admitted (a fresh bundle is checked again)
    os:putenv("EAGENT_A2A_ISSUERS", "did:fvllmp:" ++ lists:duplicate(64, $0)),
    ets:delete_all_objects(eagent_a2a_net_bundles),
    try
        ?assertEqual({error, <<"caller_not_admitted">>},
                     eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>, request(S2, Tg, <<"SendMessage">>, params(<<"c">>), #{})))
    after
        os:putenv("EAGENT_A2A_ISSUERS", binary_to_list(eagent_sig:id(IsPub))),
        ets:delete_all_objects(eagent_a2a_net_bundles)
    end.

sessions(#{target := Tg}) ->
    Other = id_of(<<"net-nocall">>),
    S = session(<<"net-caller">>, Other),
    ?assertEqual({error, <<"session_for_another_target">>},
                 eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>, request(S, Tg, <<"SendMessage">>, params(<<"a">>), #{}))),
    %% a session key certified by someone else (another member), for the caller
    #{pub := Hex} = S2 = session(<<"net-caller">>, Tg),
    {ok, NPub, NPriv} = eagent_membership:instance_key(<<"net-nocall">>),
    {ok, Forged} = eagent_membership:item(<<"fvllmp-a2a-session-key">>, [id_of(<<"net-caller">>), Tg, Hex, t(0), t(3600)], NPriv, NPub),
    ?assertEqual({error, <<"session_not_by_caller">>},
                 eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>,
                                      request(S2#{item := Forged}, Tg, <<"SendMessage">>, params(<<"b">>), #{}))),
    %% longer than an hour
    S3 = session(<<"net-caller">>, Tg, 7200),
    ?assertEqual({error, <<"session_expired">>},
                 eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>, request(S3, Tg, <<"SendMessage">>, params(<<"c">>), #{}))),
    %% signed by an Ed25519 key that was never certified
    {_, Rogue} = crypto:generate_key(eddsa, ed25519),
    #{pub := Hex4} = S4 = session(<<"net-caller">>, Tg),
    ?assertEqual({error, <<"bad_request_signature">>},
                 eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>,
                                      request(S4#{priv := Rogue, pub := Hex4}, Tg, <<"SendMessage">>, params(<<"d">>), #{}))).

depth(#{target := Tg}) ->
    S = session(<<"net-caller">>, Tg),
    %% the target's grant allows depth 2, the caller's 3: 2 is the limit
    {ok, #{depth := 2}} = eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>,
                                              request(S, Tg, <<"SendMessage">>, params(<<"a">>), #{depth => 2, parent => <<"t-origin">>})),
    ?assertEqual({error, <<"too_deep">>},
                 eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>, request(S, Tg, <<"SendMessage">>, params(<<"b">>), #{depth => 3}))),
    %% a chain that began at a task this node started: a cycle
    ok = eagent_a2a_net:mine(<<"t-out-1">>),
    ?assertEqual({error, <<"delegation_cycle">>},
                 eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>,
                                      request(S, Tg, <<"SendMessage">>, params(<<"c">>), #{depth => 1, parent => <<"t-out-1">>}))).

hybrid(#{target := Tg}) ->
    {ok, Pub, Priv} = eagent_membership:instance_key(<<"net-caller">>),
    C = eagent_sig:id(Pub),
    P = params(<<"no session">>),
    {ok, Item} = eagent_membership:item(<<"fvllmp-a2a-request">>,
                                        [C, Tg, <<"SendMessage">>, eagent_a2a_net:body_sha(P), uuid(), t(300), <<"-">>, <<"0">>], Priv, Pub),
    {ok, B} = eagent_membership:current(<<"net-caller">>),
    {ok, #{caller := C}} = eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>,
                                               P#{<<"metadata">> => #{<<"fvllmp">> => #{<<"bundle">> => B, <<"request">> => Item}}}),
    %% the same item, signed by someone else
    {ok, NPub, NPriv} = eagent_membership:instance_key(<<"net-nocall">>),
    {ok, Bad} = eagent_membership:item(<<"fvllmp-a2a-request">>,
                                       [C, Tg, <<"SendMessage">>, eagent_a2a_net:body_sha(P), uuid(), t(300), <<"-">>, <<"0">>], NPriv, NPub),
    ?assertEqual({error, <<"bad_request_signature">>},
                 eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>,
                                      P#{<<"metadata">> => #{<<"fvllmp">> => #{<<"bundle">> => B, <<"request">> => Bad}}})).

receipt(#{target := Tg}) ->
    Artifacts = [#{<<"artifactId">> => <<"answer">>, <<"parts">> => [#{<<"text">> => <<"42">>}]}],
    C = id_of(<<"net-caller">>),
    {ok, R} = eagent_a2a_net:receipt(<<"net-target">>, C, <<"task-1">>, <<"abc">>, Artifacts, completed),
    {ok, Tg, [Tg, C, <<"task-1">>, <<"abc">>, Sha, <<"completed">>, _]} = eagent_proposals:check_item(R, <<"fvllmp-a2a-receipt">>),
    ?assertEqual(eagent_jcs:sha256_hex(Artifacts), Sha).

%% AT-09, eagent as the target, against the Averato team's vectors
%% (A2A_AT09_VECTORS_v1.json, made by their independent reference caller):
%% the four requests exactly as sent, in order, at the vectors' time, under
%% their policy (with both operators' feeds), for their target's identity and
%% grant: admitted, admitted (by the bundle's hash), replayed, a changed body.
at09_test_() ->
    case built() of
        false -> ?debugMsg("SKIPPED: averato_pq is not built (native/build.sh)"), [];
        true -> {timeout, 60, fun at09/0}
    end.

at09() ->
    {ok, Bin} = file:read_file(filename:join(code:lib_dir(agents), "test/fixtures/a2a-at09-v1.json")),
    V = json:decode(Bin),
    #{<<"policy">> := Policy, <<"now">> := NowB, <<"target">> := Tg, <<"caller">> := Cl, <<"cases">> := Cases} = V,
    Now = calendar:rfc3339_to_system_time(binary_to_list(NowB)),
    %% the identities, by our own derivation from their public keys
    [?assertEqual(maps:get(<<"id">>, P), eagent_sig:id(#{classical => {ed25519, base64:decode(maps:get(<<"classical_pub">>, P))},
                                                       pq => base64:decode(maps:get(<<"ml_dsa_pub">>, P))}))
     || P <- [Tg, Cl]],
    Me = maps:get(<<"id">>, Tg),
    Terms = maps:get(<<"body">>, maps:get(<<"grant">>, maps:get(<<"bundle">>, Tg))),
    application:set_env(agents, pq_backend, eagent_pq_averato),
    Started = whereis(eagent_a2a_net) =:= undefined,
    Started andalso begin {ok, P} = eagent_a2a_net:start_link(), unlink(P) end,
    try
        [ets:delete_all_objects(T) || T <- [eagent_a2a_net_sessions, eagent_a2a_net_nonces, eagent_a2a_net_bundles]],
        Got = [begin
                   #{<<"method">> := M, <<"params">> := Params} = jsx:decode(maps:get(<<"body">>, C), [return_maps]),
                   ?assertEqual(<<"1.0">>, maps:get(<<"a2a-version">>, maps:get(<<"headers">>, C))),
                   R = case eagent_a2a_net:check(Me, Terms, Policy, M, Params, Now) of
                           {ok, #{caller := Caller}} -> ?assertEqual(maps:get(<<"id">>, Cl), Caller), <<"admitted">>;
                           {error, Code} -> Code
                       end,
                   {maps:get(<<"name">>, C), R}
               end || C <- Cases],
        ?assertEqual([{maps:get(<<"name">>, C), maps:get(<<"expect">>, C)} || C <- Cases], Got)
    after
        Started andalso gen_server:stop(eagent_a2a_net),
        application:unset_env(agents, pq_backend)
    end.

%% eagent's own AT-09 vectors, for the Averato team to check with their
%% verifier and audit(): eagent's test members (keys made in the key process
%% for this run only), a request from the caller as eagent sends it, the
%% target's admission, its task's artifacts and its signed receipt. Written
%% when EAGENT_A2A_VECTORS names a file; otherwise only checked.
vectors(#{target := Tg}) ->
    S = session(<<"net-caller">>, Tg),
    P0 = #{<<"message">> => #{<<"role">> => <<"ROLE_USER">>, <<"messageId">> => <<"v-1">>, <<"contextId">> => <<"t-out-v1">>,
                             <<"parts">> => [#{<<"text">> => <<"What is the pressure at P-301?">>, <<"mediaType">> => <<"text/plain">>}]}},
    P1 = request(S, Tg, <<"SendMessage">>, P0, #{}),
    {ok, #{caller := C, request_sha := RSha}} = eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>, P1),
    Arts = [#{<<"artifactId">> => <<"answer">>, <<"name">> => <<"answer">>,
              <<"parts">> => [#{<<"text">> => <<"4.2 bar, steady for the last hour.">>, <<"mediaType">> => <<"text/plain">>}]}],
    {ok, Receipt} = eagent_a2a_net:receipt(<<"net-target">>, C, <<"task-v1">>, RSha, Arts, completed),
    P2 = request(S, Tg, <<"SendMessage">>, P0#{<<"message">> := (maps:get(<<"message">>, P0))#{<<"messageId">> => <<"v-2">>}},
                 #{bundle => sha, session_key => false}),
    {ok, _} = eagent_a2a_net:admit(<<"net-target">>, <<"SendMessage">>, P2),
    {ok, CB} = eagent_membership:current(<<"net-caller">>),
    {ok, TB} = eagent_membership:current(<<"net-target">>),
    Now = erlang:system_time(second),
    Policy = (eagent_a2a_net:policy(Now))#{<<"now">> => t(0)},
    Rpc = fun(Id, Params) -> jsx:encode(#{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id, <<"method">> => <<"SendMessage">>,
                                          <<"params">> => Params}) end,
    V = #{<<"format">> => <<"fvllmp-a2a-vectors/1">>, <<"for">> => <<"AT-09, eagent's side">>, <<"a2a_version">> => <<"1.0">>,
          <<"warning">> => <<"TEST-ONLY keys, made for this run. Never use them.">>,
          <<"made_by">> => <<"eagent (apps/agents/test/eagent_a2a_net_test.erl, vectors/1)">>,
          <<"now">> => t(0), <<"policy">> => Policy,
          <<"caller">> => #{<<"id">> => C, <<"bundle">> => CB},
          <<"target">> => #{<<"id">> => Tg, <<"bundle">> => TB},
          <<"cases">> => [#{<<"name">> => <<"first request: bundle and session key (eagent as caller)">>,
                            <<"headers">> => #{<<"content-type">> => <<"application/json">>, <<"a2a-version">> => <<"1.0">>},
                            <<"body">> => Rpc(1, P1), <<"expect">> => <<"admitted">>},
                          #{<<"name">> => <<"second request, same session: bundle_sha256 only">>,
                            <<"headers">> => #{<<"content-type">> => <<"application/json">>, <<"a2a-version">> => <<"1.0">>},
                            <<"body">> => Rpc(2, P2), <<"expect">> => <<"admitted">>}],
          <<"receipt">> => #{<<"for_case">> => 0, <<"task">> => #{<<"id">> => <<"task-v1">>, <<"artifacts">> => Arts},
                             <<"request_sha256">> => RSha, <<"item">> => Receipt,
                             <<"audit">> => <<"session: cases[0] params.metadata.fvllmp.session_key; request: its .request; "
                                              "params: cases[0] params; receipt: this item; task: this task">>}},
    case os:getenv("EAGENT_A2A_VECTORS") of
        F when is_list(F), F =/= "" -> ok = file:write_file(F, json:format(V)), ?debugFmt("vectors written to ~s", [F]);
        _ -> ok
    end.
