%% eagent_a2a_net: agent to agent between members of the agent network
%% (formats v0.2 §4; plan D2): what an eagent instance, as the target,
%% checks before it takes a request, and the receipt it signs after.
%%
%% The request carries everything in params.metadata.fvllmp (never in HTTP
%% headers): the caller's bundle (or, after the first request, its hash), a
%% session key certified once by the caller's hybrid key, and the request
%% statement signed with that session key (Ed25519), or a full hybrid item.
%%
%%   fvllmp-a2a-session-key|<caller>|<target>|<Ed25519 public, hex>|<issued_at>|<expires_at>
%%   fvllmp-a2a-request|<caller>|<target>|<method>|<body_sha256>|<nonce>|<expires_at>|<parent or ->|<depth>
%%   fvllmp-a2a-receipt|<target>|<caller>|<task_id>|<request_sha256>|<result_sha256>|<state>|<completed_at>
%%
%% The target checks, by itself and nobody else (§4.3):
%%   - its own membership, and a2a:serve in its own grant;
%%   - the caller's bundle, against this node's policy, privileged (a fresh
%%     operator feed): checked again after FRESH_S;
%%   - a2a:call in the caller's grant;
%%   - the session key: by the caller (or one of its nodes), for this target,
%%     in force, at most an hour;
%%   - the request: caller, target, method, the body's hash, the expiry, a
%%     nonce never seen before;
%%   - the depth, against both grants' max_delegation_depth; and a cycle: a
%%     request whose chain began at a task this node started (mine/1).
%%
%% The policy (who this node trusts) is the owner's, from the environment:
%%   EAGENT_A2A_CHARTERS  Charter hashes accepted (default: Charter v1)
%%   EAGENT_A2A_ISSUERS   attestation issuers accepted (comma-separated
%%                        did:fvllmp ids); none: nobody is admitted
-module(eagent_a2a_net).
-behaviour(gen_server).

-export([start_link/0, admit/3, admit/4, check/6, receipt/6, body_sha/1, mine/1, policy/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(SESSIONS, eagent_a2a_net_sessions).   %% {PubHex, Caller, Target, ExpiresS}
-define(NONCES, eagent_a2a_net_nonces).       %% {Nonce, ExpiresS}
-define(BUNDLES, eagent_a2a_net_bundles).     %% {BundleSha, Admitted, CheckedAtS}
-define(MINE, eagent_a2a_net_mine).           %% {TaskRef, ExpiresS}
-define(FRESH_S, 900).                        %% privileged: the caller's membership at most this old
-define(SESSION_MAX_S, 3600 + 60).
-define(SKEW_S, 60).
-define(MAX_DEPTH, 3).
-define(CHARTER_V1, <<"9ec14806151afae3aa51a8861ca4788cfe39727d32c22fab8d1f92f30daae3eb">>).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% admit(Instance, Method, Params[, NowS]) -> {ok, Admitted} | {error, Code}:
%% Admitted = #{caller, request_sha, depth, parent, membership}. Code is a
%% short binary, as the reference agent names its refusals.
admit(Instance, Method, Params) -> admit(Instance, Method, Params, erlang:system_time(second)).

admit(Instance, Method, Params, Now) ->
    try
        {Me, MyTerms} = me(Instance),
        check(Me, MyTerms, policy(Now), Method, Params, Now)
    catch
        throw:Code when is_atom(Code) -> {error, atom_to_binary(Code)};
        error:badarg -> {error, <<"not_ready">>}
    end.

%% check(TargetId, TargetTerms, Policy, Method, Params, NowS): the checks
%% themselves, for a target given by its identity and its grant's terms, under
%% a given verifier policy (the vectors' too: AT-09).
check(Me, MyTerms, Policy, Method, Params, Now) ->
    F = fvllmp(Params),
    try
        Adm = caller(F, Policy, Now),
        lists:member(<<"a2a:call">>, maps:get(<<"scopes">>, Adm, [])) orelse throw(not_allowed),
        Caller = maps:get(<<"agent">>, Adm),
        Nodes = maps:get(<<"nodes">>, Adm, []),
        ok = session_key(F, Caller, Nodes, Me, Now),
        Req = case maps:get(<<"request">>, F, undefined) of R when is_map(R) -> R; _ -> throw(request_required) end,
        St = case maps:get(<<"statement">>, Req, undefined) of S when is_binary(S) -> S; _ -> throw(request_required) end,
        [Tag, Caller1, Target, M, Sha, Nonce, Exp, Parent, DepthB] =
            case binary:split(St, <<"|">>, [global]) of L when length(L) =:= 9 -> L; _ -> throw(bad_request_statement) end,
        (Tag =:= <<"fvllmp-a2a-request">> andalso Caller1 =:= Caller andalso Target =:= Me andalso M =:= Method)
            orelse throw(bad_request_statement),
        ok = request_signature(Req, St, Caller, Nodes, Now),
        Sha =:= body_sha(Params) orelse throw(body_does_not_match),
        ExpS = time(Exp),
        ExpS >= Now orelse throw(request_expired),
        (byte_size(Nonce) >= 16 andalso byte_size(Nonce) =< 128) orelse throw(bad_nonce),
        ets:insert_new(?NONCES, {Nonce, ExpS + ?SKEW_S}) orelse throw(replayed),
        Depth = try binary_to_integer(DepthB) catch _:_ -> throw(too_deep) end,
        Limit = lists:min([?MAX_DEPTH, depth_of(MyTerms), depth_of(maps:get(<<"terms">>, Adm, #{}))]),
        (Depth >= 0 andalso Depth =< Limit) orelse throw(too_deep),
        (Parent =:= <<"-">> orelse ets:lookup(?MINE, Parent) =:= []) orelse throw(delegation_cycle),
        {ok, #{caller => Caller, request_sha => sha_hex(St), depth => Depth, parent => Parent, membership => Adm}}
    catch
        throw:Code when is_atom(Code) -> {error, atom_to_binary(Code)};
        throw:{Code, _} when is_atom(Code) -> {error, atom_to_binary(Code)};
        error:badarg -> {error, <<"not_ready">>}    %% the tables aren't there: the agent network is off
    end.

fvllmp(#{<<"metadata">> := #{<<"fvllmp">> := F}}) when is_map(F) -> F;
fvllmp(_) -> #{}.

%% The target: this instance, a member, allowed to serve.
me(Instance) ->
    case catch eagent_membership:stored(Instance) of
        {ok, #{<<"parts">> := #{<<"grant">> := G}}} ->
            {ok, Pub, _} = eagent_membership:instance_key(Instance),
            Terms = maps:get(<<"body">>, G, #{}),
            lists:member(<<"a2a:serve">>, maps:get(<<"scopes">>, Terms, [])) orelse throw(target_does_not_serve),
            {eagent_sig:id(Pub), Terms};
        _ -> throw(target_not_a_member)
    end.

%% The caller's membership: once per bundle, again after FRESH_S.
caller(F, Policy, Now) ->
    {Sha, Bundle} = case F of
        #{<<"bundle">> := B} when is_map(B) -> {eagent_jcs:sha256_hex(B), B};
        #{<<"bundle_sha256">> := S} when is_binary(S) -> {S, none};
        _ -> throw(bundle_required)
    end,
    case ets:lookup(?BUNDLES, Sha) of
        [{_, Adm, At}] when Now - At =< ?FRESH_S -> Adm;
        _ when Bundle =:= none -> throw(bundle_required);
        _ ->
            case check_bundle(Bundle, Policy) of
                {ok, Adm} -> ets:insert(?BUNDLES, {Sha, Adm, Now}), Adm;
                {error, Why} ->
                    logger:notice("[a2a-net] a caller's bundle not admitted: ~s", [Why]),
                    throw({caller_not_admitted, Why})
            end
    end.

%% The membership verifier is the Averato team's averato_pq, which eagent does not carry
%% (2026-12-17: no dependency on a library that is not here). Without it, a caller is refused
%% with a reason, not by a crash.
check_bundle(Bundle, Policy) ->
    case code:ensure_loaded(averato_pq) of
        {module, averato_pq} -> averato_pq:check_bundle(Bundle, Policy);
        _ -> {error, <<"no membership verifier on this node (averato_pq is not installed)">>}
    end.

%% policy(NowS): this node's verifier policy for callers (privileged).
policy(Now) ->
    #{<<"now">> => rfc3339(Now),
      <<"charters">> => env_list("EAGENT_A2A_CHARTERS", [?CHARTER_V1]),
      <<"issuers">> => env_list("EAGENT_A2A_ISSUERS", []),
      <<"governance">> => [], <<"required_feeds">> => [],
      <<"feeds">> => catch_list(feeds), <<"privileged">> => true,
      %% witnesses' statements (formats v0.2 §3), and how many this node wants
      <<"fresh">> => catch_list(fresh), <<"freshness_quorum">> => quorum()}.

catch_list(F) ->
    case catch eagent_revocations:F() of L when is_list(L) -> L; _ -> [] end.

quorum() ->
    case catch list_to_integer(os:getenv("EAGENT_FRESHNESS_QUORUM", "1")) of N when is_integer(N), N >= 1 -> N; _ -> 1 end.

env_list(Var, Default) ->
    case os:getenv(Var) of
        V when is_list(V), V =/= "" -> [list_to_binary(string:trim(X)) || X <- string:split(V, ",", all), string:trim(X) =/= ""];
        _ -> Default
    end.

%% A session key in this request: certified by the caller (or one of its
%% nodes), for this target, in force, at most an hour; kept until it ends.
session_key(#{<<"session_key">> := Item}, Caller, Nodes, Me, Now) when is_map(Item) ->
    case eagent_proposals:check_item(Item, <<"fvllmp-a2a-session-key">>) of
        {ok, Signer, [Caller, Me, Pub, _Issued, Exp]} ->
            (Signer =:= Caller orelse lists:member(Signer, Nodes)) orelse throw(session_not_by_caller),
            ExpS = time(Exp),
            (ExpS >= Now andalso ExpS - Now =< ?SESSION_MAX_S) orelse throw(session_expired),
            is_hex(Pub, 64) orelse throw(bad_session_key),
            ets:insert(?SESSIONS, {Pub, Caller, Me, ExpS}),
            ok;
        {ok, _, [Caller, _Other | _]} -> throw(session_for_another_target);
        {ok, _, _} -> throw(session_not_by_caller);
        {error, _} -> throw(bad_session_key)
    end;
session_key(_, _, _, _, _) -> ok.

%% Signed by a session key of this caller (Ed25519 alone), or a full hybrid item.
request_signature(#{<<"session_sig">> := SigB} = Req, St, Caller, _Nodes, Now) ->
    Pub = case maps:get(<<"session_key">>, Req, undefined) of
              P when is_binary(P) -> P;
              _ -> case ets:match(?SESSIONS, {'$1', Caller, '_', '_'}) of [[P] | _] -> P; _ -> throw(no_session) end
          end,
    case ets:lookup(?SESSIONS, Pub) of
        [{_, Caller, _, Exp}] when Exp >= Now -> ok;
        _ -> throw(no_session)
    end,
    Sig = try base64:decode(SigB) catch _:_ -> throw(bad_request_signature) end,
    (try crypto:verify(eddsa, none, St, Sig, [binary:decode_hex(Pub), ed25519]) catch _:_ -> false end)
        orelse throw(bad_request_signature),
    ok;
request_signature(Req, _St, Caller, Nodes, _Now) ->
    case eagent_proposals:check_item(Req, <<"fvllmp-a2a-request">>) of
        {ok, Signer, _} -> (Signer =:= Caller orelse lists:member(Signer, Nodes)) orelse throw(bad_request_signature), ok;
        _ -> throw(bad_request_signature)
    end.

%% body_sha(Params): the SHA-256 (hex) of the JCS form of the JSON-RPC
%% params without metadata.fvllmp (and without metadata, if then empty).
body_sha(Params) when is_map(Params) ->
    P = case Params of
            #{<<"metadata">> := M} when is_map(M) ->
                case maps:remove(<<"fvllmp">>, M) of
                    E when map_size(E) =:= 0 -> maps:remove(<<"metadata">>, Params);
                    M1 -> Params#{<<"metadata">> := M1}
                end;
            _ -> Params
        end,
    eagent_jcs:sha256_hex(P);
body_sha(_) -> eagent_jcs:sha256_hex(#{}).

%% receipt(Instance, Caller, TaskId, RequestSha, Artifacts, State) -> {ok, Item}:
%% the target's signed receipt (§4.4), over the JCS hash of the task's final
%% artifacts. State: completed | failed | canceled | rejected.
receipt(Instance, Caller, TaskId, RequestSha, Artifacts, State) ->
    {ok, Pub, Priv} = eagent_membership:instance_key(Instance),
    Fields = [eagent_sig:id(Pub), Caller, TaskId, RequestSha, eagent_jcs:sha256_hex(Artifacts),
              atom_to_binary(State), rfc3339(erlang:system_time(second))],
    eagent_membership:item(<<"fvllmp-a2a-receipt">>, Fields, Priv, Pub).

%% mine(TaskRef): a task this node started as a caller: a request whose chain
%% began there is a cycle (kept a day).
mine(TaskRef) -> ets:insert(?MINE, {TaskRef, erlang:system_time(second) + 86400}), ok.

depth_of(#{<<"max_delegation_depth">> := D}) when is_integer(D), D >= 0 -> D;
depth_of(_) -> ?MAX_DEPTH.

is_hex(B, N) -> byte_size(B) =:= N andalso re:run(B, <<"^[0-9a-f]+$">>) =/= nomatch.

sha_hex(B) -> binary:encode_hex(crypto:hash(sha256, B), lowercase).

time(B) when is_binary(B) ->
    try calendar:rfc3339_to_system_time(binary_to_list(B)) catch _:_ -> throw(bad_time) end;
time(_) -> throw(bad_time).

rfc3339(S) -> list_to_binary(calendar:system_time_to_rfc3339(S, [{offset, "Z"}])).

%% -- the tables' owner, and their sweep ---------------------------------------

init([]) ->
    [ets:new(T, [named_table, public, set, {write_concurrency, true}]) || T <- [?SESSIONS, ?NONCES, ?BUNDLES, ?MINE]],
    erlang:send_after(60_000, self(), sweep),
    {ok, #{}}.

%% a table for eagent_a2a_call's sessions, owned here
handle_call({table, Name}, _, S) ->
    _ = case ets:whereis(Name) of undefined -> ets:new(Name, [named_table, public, set]); _ -> ok end,
    {reply, ok, S};
handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info(sweep, S) ->
    Now = erlang:system_time(second),
    ets:select_delete(?SESSIONS, [{{'_', '_', '_', '$1'}, [{'<', '$1', Now}], [true]}]),
    ets:select_delete(?NONCES, [{{'_', '$1'}, [{'<', '$1', Now}], [true]}]),
    ets:select_delete(?MINE, [{{'_', '$1'}, [{'<', '$1', Now}], [true]}]),
    ets:select_delete(?BUNDLES, [{{'_', '_', '$1'}, [{'<', '$1', Now - ?FRESH_S}], [true]}]),
    erlang:send_after(60_000, self(), sweep),
    {noreply, S};
handle_info(_, S) -> {noreply, S}.
