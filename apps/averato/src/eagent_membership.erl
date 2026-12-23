%% eagent_membership: an instance's membership of the agent network (the
%% formats v0.1 agreed with the Averato team, §1.3 and §2).
%%
%% Each instance has a hybrid key (Ed25519 + ML-DSA-65) in the key process
%% (eagent_keyd), named "agent-<instance id>"; its identity is the agent's
%% id. Each node has its own key ("node"); the instance key delegates to it,
%% so a cluster can serve the instance from any node.
%%
%% The bundle an agent carries: its key, its own Charter acceptance, the
%% operator's grant (signed by the operator, never by the agent), the
%% operator's acceptance and attestations, and the node delegations. Anyone
%% verifies it locally, with no call to anyone; eagent's bundles are checked
%% with the shared verifier (averato_pq:check_bundle/2).
-module(eagent_membership).

-export([instance_key/1, node_key/0, item/4, item/5, agent_acceptance/4, delegation/4, bundle/2]).
-export([grant/6, operator_acceptance/5, attestation/7, operator/2, party/1, id_hash/1]).
-export([store/2, stored/1, current/1, channel_proof/4, check_parts/2, approvers/1]).
-export([set_public_profile/2, public_profile/1, publication/1]).
-export([set_witness/2, witness/1]).

-define(BUNDLE_FORMAT, <<"fvllmp-bundle/0.1">>).
-define(BUNDLE_FORMAT_FEEDS, <<"fvllmp-bundle/0.2">>).   %% with feeds (formats v0.2 §2.5)
-define(DELEGATION_DAYS, 89).                             %% at most 90 (formats §2.1)
-define(RENEW_DAYS, 7).

%% ── Keys ────────────────────────────────────────────────────────────────────

%% The instance's key, made in the key process the first time.
-spec instance_key(binary()) -> {ok, eagent_sig:pub(), eagent_sig:priv()} | {error, term()}.
instance_key(InstanceId) -> named_key(<<"agent-", InstanceId/binary>>).

%% This node's key.
node_key() -> named_key(<<"node">>).

named_key(Name) ->
    case eagent_keyd:pub(Name) of
        {ok, Pub, _} -> {ok, Pub, {keyd, Name}};
        {error, _} -> eagent_sig:keygen(ed25519, Name)
    end.

%% ── Signed items (formats §1.3) ─────────────────────────────────────────────

%% item(Tag, Fields, Priv, Pub[, Body]) -> the signed item: the statement, its
%% signer's identity and public keys, both signatures (base64), and the JCS
%% body when the statement hashes one.
item(Tag, Fields, Priv, Pub) -> item(Tag, Fields, Priv, Pub, none).
item(Tag, Fields, Priv, #{classical := {Alg, CPub}, pq := QPub} = Pub, Body) ->
    case eagent_sig:sign(Tag, Fields, Priv) of
        {ok, St, #{classical := CS, pq := QS}} ->
            I = #{<<"statement">> => St, <<"signer">> => eagent_sig:id(Pub),
                  <<"classical">> => alg(Alg),
                  <<"classical_pub">> => base64:encode(CPub), <<"ml_dsa_pub">> => base64:encode(QPub),
                  <<"classical_sig">> => base64:encode(CS), <<"ml_dsa_sig">> => base64:encode(QS)},
            {ok, case Body of none -> I; _ -> I#{<<"body">> => Body} end};
        {error, _} = E -> E
    end.

alg(ed25519) -> <<"ed25519">>;
alg(ecdsa_p256) -> <<"ecdsa-p256">>.

%% The 64 hex characters of an identity (an "identity hash" field).
id_hash(<<"did:fvllmp:", H/binary>>) -> H.

%% A party's public part, as the bundle carries it.
party(#{classical := {Alg, CPub}, pq := QPub} = Pub) ->
    #{<<"id">> => eagent_sig:id(Pub), <<"classical">> => alg(Alg),
      <<"classical_pub">> => base64:encode(CPub), <<"ml_dsa_pub">> => base64:encode(QPub)}.

%% ── The agent's own statements (§2.1, §2.3) ─────────────────────────────────

%% fvllmp-charter-agent|<charter_hash>|<agent_id>|<operator identity hash>|<accepted_at>
agent_acceptance(InstanceId, CharterHash, OperatorId, At) ->
    with_instance(InstanceId, fun(Pub, Priv) ->
        item(<<"fvllmp-charter-agent">>, [CharterHash, eagent_sig:id(Pub), id_hash(OperatorId), At], Priv, Pub)
    end).

%% fvllmp-delegate|<agent_id>|<node_id>|<issued_at>|<not_after> (at most 90 days)
delegation(InstanceId, NodeId, IssuedAt, NotAfter) ->
    with_instance(InstanceId, fun(Pub, Priv) ->
        item(<<"fvllmp-delegate">>, [eagent_sig:id(Pub), NodeId, IssuedAt, NotAfter], Priv, Pub)
    end).

with_instance(InstanceId, F) ->
    case instance_key(InstanceId) of
        {ok, Pub, Priv} -> F(Pub, Priv);
        {error, _} = E -> E
    end.

%% ── The operator's and issuers' statements (§2.2–2.4) ──────────────────────
%% Signed with their own keys, never the agent's: these are here for the
%% operator's tools and the tests.

%% fvllmp-grant|<operator_id>|<agent_id>|<terms_sha256>|<issued_at>|<not_after>
grant({OpPub, OpPriv}, AgentId, Terms, IssuedAt, NotAfter, _Opts) ->
    item(<<"fvllmp-grant">>, [eagent_sig:id(OpPub), AgentId, eagent_jcs:sha256_hex(Terms), IssuedAt, NotAfter],
         OpPriv, OpPub, Terms).

%% fvllmp-charter-operator|<charter_hash>|<operator identity hash>|<accepted_at>|<operator name>
operator_acceptance({OpPub, OpPriv}, CharterHash, At, Name, _Opts) ->
    item(<<"fvllmp-charter-operator">>, [CharterHash, id_hash(eagent_sig:id(OpPub)), At, Name], OpPriv, OpPub).

%% fvllmp-attest|<issuer_id>|<operator_id>|<operator name>|<what>|<issued_at>|<not_after>
attestation({IsPub, IsPriv}, OperatorId, Name, What, IssuedAt, NotAfter, _Opts) ->
    item(<<"fvllmp-attest">>, [eagent_sig:id(IsPub), OperatorId, Name, What, IssuedAt, NotAfter], IsPriv, IsPub).

%% The bundle's "operator": its public part and its Charter acceptances.
operator(OpPub, Acceptances) ->
    (party(OpPub))#{<<"acceptances">> => Acceptances}.

%% ── The bundle (§2.5) ───────────────────────────────────────────────────────

%% bundle(InstanceId, Parts) -> {ok, Bundle}. Parts: grant, operator,
%% attestations (from the operator and issuers), acceptances and delegations
%% (the agent's, made with agent_acceptance/4 and delegation/4), profile.
bundle(InstanceId, Parts) ->
    case instance_key(InstanceId) of
        {ok, Pub, _} ->
            Feeds = maps:get(feeds, Parts, none),
            Format = case Feeds of none -> ?BUNDLE_FORMAT; _ -> ?BUNDLE_FORMAT_FEEDS end,
            B0 = case Feeds of none -> #{}; _ -> #{<<"feeds">> => Feeds} end,
            {ok, B0#{<<"format">> => Format,
                   <<"agent">> => party(Pub),
                   <<"acceptances">> => maps:get(acceptances, Parts, []),
                   <<"grant">> => maps:get(grant, Parts),
                   <<"operator">> => maps:get(operator, Parts),
                   <<"attestations">> => maps:get(attestations, Parts, []),
                   <<"delegations">> => maps:get(delegations, Parts, []),
                   <<"profile">> => maps:get(profile, Parts, #{})}};
        {error, _} = E -> E
    end.

%% ── An instance's membership, kept on this node ─────────────────────────────
%% The operator's parts (the grant, the operator with its acceptances, the
%% attestations, where the feeds are) are given by the operator, checked, and
%% kept; the agent's own statements (its Charter acceptances, its node
%% delegation) are made here, kept, and renewed when they near their end.

%% store(InstanceId, Parts) -> ok | {error, Why}. Parts (JSON): grant,
%% operator, attestations, feeds.
store(InstanceId, Parts) ->
    case check_parts(InstanceId, Parts) of
        ok ->
            %% the owner's public profile stays across a new grant
            Keep = case stored(InstanceId) of
                       {ok, Old} -> maps:with([<<"public_profile">>, <<"witness">>], Old);
                       _ -> #{}
                   end,
            write(InstanceId, Keep#{<<"parts">> => maps:with([<<"grant">>, <<"operator">>, <<"attestations">>, <<"feeds">>], Parts)});
        E -> E
    end.

%% stored(InstanceId) -> {ok, Record} | none.
stored(InstanceId) ->
    case file:read_file(file(InstanceId)) of
        {ok, B} -> try {ok, json:decode(B)} catch _:_ -> none end;
        _ -> none
    end.

%% approvers(InstanceId) -> {ok, [Id]} | none: who may decide the agent's
%% signed proposals (formats v0.2 §5): the grant's operator and the
%% approvers its terms list. none: not a member.
approvers(InstanceId) ->
    case stored(InstanceId) of
        {ok, #{<<"parts">> := #{<<"grant">> := G}}} ->
            case eagent_proposals:check_item(G, <<"fvllmp-grant">>) of
                {ok, OpId, _} ->
                    Listed = [A || A <- maps:get(<<"approvers">>, maps:get(<<"body">>, G, #{}), []), is_binary(A)],
                    {ok, lists:usort([OpId | Listed])};
                _ -> none
            end;
        _ -> none
    end.

%% ── The published profile (formats v0.2 §2.6, plan D1) ──────────────────────
%%
%% What the owner chooses to show of the agent, and nothing else: the
%% instance's own profile (its instructions, tools, documents) is never
%% published. Set by the owner, kept with the membership, carried in the
%% bundle's `profile', and published only when the owner publishes it.

-define(PP_LIMITS, #{<<"name">> => 80, <<"title">> => 120, <<"description">> => 1000}).

%% set_public_profile(InstanceId, Profile | null) -> ok | {error, Why}:
%% name (required), title, description, skills (at most 20, each at most 40
%% characters), messenger ({url: https://…, agent}, a version 1 endpoint).
%% null removes it. The agent must be a member.
set_public_profile(InstanceId, null) ->
    case stored(InstanceId) of
        {ok, Rec} -> write(InstanceId, maps:remove(<<"public_profile">>, Rec));
        none -> {error, not_a_member}
    end;
set_public_profile(InstanceId, P) when is_map(P) ->
    case {stored(InstanceId), check_public_profile(P)} of
        {none, _} -> {error, not_a_member};
        {_, {error, _} = E} -> E;
        {{ok, Rec}, {ok, Clean}} -> write(InstanceId, Rec#{<<"public_profile">> => Clean})
    end;
set_public_profile(_, _) ->
    {error, bad_profile}.

check_public_profile(P) ->
    Texts = maps:with(maps:keys(?PP_LIMITS), P),
    Long = [K || {K, V} <- maps:to_list(Texts), not is_binary(V) orelse string:length(V) > maps:get(K, ?PP_LIMITS)],
    Skills = maps:get(<<"skills">>, P, []),
    SkillsOk = is_list(Skills) andalso length(Skills) =< 20
        andalso lists:all(fun(X) -> is_binary(X) andalso X =/= <<>> andalso string:length(X) =< 40 end, Skills),
    Msg = maps:get(<<"messenger">>, P, none),
    MsgOk = case Msg of
                none -> true;
                #{<<"url">> := <<"https://", _/binary>> = U, <<"agent">> := A} when is_binary(A) ->
                    byte_size(U) =< 300 andalso byte_size(A) =< 80;
                _ -> false
            end,
    Name = maps:get(<<"name">>, P, undefined),
    if
        not is_binary(Name); Name =:= <<>> -> {error, name_required};
        Long =/= [] -> {error, {too_long_or_not_text, hd(Long)}};
        not SkillsOk -> {error, bad_skills};
        not MsgOk -> {error, bad_messenger};
        true ->
            Clean = Texts#{<<"skills">> => Skills},
            {ok, case Msg of none -> Clean; _ -> Clean#{<<"messenger">> => maps:with([<<"url">>, <<"agent">>], Msg)} end}
    end.

%% public_profile(InstanceId) -> {ok, Profile} | none.
public_profile(InstanceId) ->
    case stored(InstanceId) of
        {ok, #{<<"public_profile">> := PP}} -> {ok, PP};
        _ -> none
    end.

%% publication(InstanceId) -> {ok, Publication} | none | {error, Why}: what
%% an index takes (PUT /profiles/<agent hash>): the agent's current bundle,
%% and fvllmp-profile|<agent_id>|<bundle_sha256>|<published_at> signed by the
%% instance key. none: not a member, or no public profile set.
publication(InstanceId) ->
    case {public_profile(InstanceId), current(InstanceId)} of
        {{ok, _}, {ok, Bundle}} ->
            {ok, Pub, Priv} = instance_key(InstanceId),
            AgentId = eagent_sig:id(Pub),
            Sha = eagent_jcs:sha256_hex(Bundle),
            case item(<<"fvllmp-profile">>, [AgentId, Sha, rfc3339(erlang:system_time(second))], Priv, Pub) of
                {ok, Item} -> {ok, #{<<"format">> => <<"fvllmp-profile/0.1">>, <<"profile">> => Item, <<"bundle">> => Bundle,
                                     <<"agent_hash">> => id_hex(AgentId)}};
                E -> E
            end;
        {none, _} -> none;
        {_, none} -> none;
        {_, E} -> E
    end.

id_hex(<<"did:fvllmp:", H/binary>>) -> H.

%% ── The operator's witness (protocol 2.3 §8.5) ──────────────────────────────
%%
%% The operator's fvllmp-feed-freshness delegation naming the owner's phone as
%% a witness of its revocation feed, and the mirrors the phone puts its
%% statements to. The companion hands it to the phone (feed.witness) once the
%% channel is sealed; the phone keeps it only if it names that phone's own
%% account. Set by the owner; kept across a new grant.

%% set_witness(InstanceId, #{delegation, mirrors} | null) -> ok | {error, Why}
set_witness(InstanceId, null) ->
    case stored(InstanceId) of
        {ok, Rec} -> write(InstanceId, maps:remove(<<"witness">>, Rec));
        none -> {error, not_a_member}
    end;
set_witness(InstanceId, #{<<"delegation">> := D, <<"mirrors">> := Ms}) when is_list(Ms) ->
    Now = erlang:system_time(second),
    maybe
        {ok, #{<<"parts">> := #{<<"grant">> := G}} = Rec} ?= case stored(InstanceId) of none -> {error, not_a_member}; R -> R end,
        {ok, OpId, _} ?= item_ok(G, <<"fvllmp-grant">>, grant),
        {ok, OpId, [OpId, _Witness, _Issued, NotAfter]} ?= item_ok(D, <<"fvllmp-feed-freshness">>, delegation),
        true ?= (time(NotAfter) > Now) orelse {error, delegation_ended},
        true ?= (Ms =/= [] andalso length(Ms) =< 5 andalso
                 lists:all(fun(M) -> is_binary(M) andalso re:run(M, <<"^https://[^\\s]{1,200}$">>) =/= nomatch end, Ms))
                    orelse {error, bad_mirrors},
        write(InstanceId, Rec#{<<"witness">> => #{<<"delegation">> => D, <<"mirrors">> => Ms}})
    else
        {ok, _, _} -> {error, not_the_operators_delegation};
        E -> E
    end;
set_witness(_, _) -> {error, delegation_and_mirrors}.

witness(InstanceId) ->
    case stored(InstanceId) of
        {ok, #{<<"witness">> := W}} -> {ok, W};
        _ -> none
    end.

%% check_parts(InstanceId, Parts) -> ok | {error, Why}: the grant names this
%% instance's agent and the operator, is signed by the operator, hashes its
%% terms and hasn't ended; the operator's identity matches its keys and its
%% Charter acceptances are its own; the attestations are of this operator.
check_parts(InstanceId, #{<<"grant">> := G, <<"operator">> := Op} = Parts) ->
    Now = erlang:system_time(second),
    maybe
        {ok, AgPub, _} ?= instance_key(InstanceId),
        AgentId = eagent_sig:id(AgPub),
        {ok, OpId, [OpId, AgentId, TermsSha, _Issued, NotAfter]} ?= item_ok(G, <<"fvllmp-grant">>, grant),
        true ?= (TermsSha =:= eagent_jcs:sha256_hex(maps:get(<<"body">>, G, #{}))) orelse {error, grant_terms_hash},
        true ?= (time(NotAfter) > Now) orelse {error, grant_ended},
        true ?= (maps:get(<<"id">>, Op, none) =:= OpId) orelse {error, operator_is_not_the_grants},
        true ?= (party_id(Op) =:= OpId) orelse {error, operator_keys_mismatch},
        [_ | _] = Accs ?= maps:get(<<"acceptances">>, Op, []),
        true ?= lists:all(fun(A) -> acceptance_of(A, OpId) end, Accs) orelse {error, operator_acceptance},
        Atts = maps:get(<<"attestations">>, Parts, []),
        true ?= is_list(Atts) andalso lists:all(fun(A) -> attestation_of(A, OpId) end, Atts)
                    orelse {error, attestation},
        true ?= is_map(maps:get(<<"feeds">>, Parts, #{})) orelse {error, feeds},
        ok
    else
        [] -> {error, no_operator_acceptance};
        {error, _} = E -> E;
        {ok, _, _} -> {error, grant_not_for_this_agent};
        Other -> {error, Other}
    end;
check_parts(_, _) ->
    {error, grant_and_operator_needed}.

item_ok(Item, Tag, What) ->
    case eagent_proposals:check_item(Item, Tag) of
        {ok, Signer, Fields} -> {ok, Signer, Fields};
        {error, Why} -> {error, {What, Why}}
    end.

acceptance_of(A, OpId) ->
    H = id_hash(OpId),
    case eagent_proposals:check_item(A, <<"fvllmp-charter-operator">>) of
        {ok, OpId, [_Charter, H, _At, _Name]} -> true;
        _ -> false
    end.

attestation_of(A, OpId) ->
    case eagent_proposals:check_item(A, <<"fvllmp-attest">>) of
        {ok, Issuer, [Issuer, OpId, _Name, _What, _Issued, _NotAfter]} -> true;
        _ -> false
    end.

party_id(#{<<"classical">> := C, <<"classical_pub">> := CP, <<"ml_dsa_pub">> := QP}) ->
    try eagent_sig:id(#{classical => {alg_of(C), base64:decode(CP)}, pq => base64:decode(QP)})
    catch _:_ -> none
    end;
party_id(_) -> none.

alg_of(<<"ed25519">>) -> ed25519;
alg_of(<<"ecdsa-p256">>) -> ecdsa_p256.

%% current(InstanceId) -> {ok, Bundle} | none | {error, Why}: the bundle the
%% agent carries now, its own statements made or renewed as needed.
current(InstanceId) ->
    case stored(InstanceId) of
        none -> none;
        {ok, #{<<"parts">> := P} = Rec} ->
            #{<<"operator">> := #{<<"id">> := OpId, <<"acceptances">> := OpAccs}} = P,
            Charters = lists:usort([C || A <- OpAccs,
                                         {ok, _, [C | _]} <- [eagent_proposals:check_item(A, <<"fvllmp-charter-operator">>)]]),
            Now = erlang:system_time(second),
            Old = maps:get(<<"agent_acceptances">>, Rec, #{}),
            Accs = maps:from_list(
                     [{C, case Old of
                              #{C := Item} -> Item;
                              _ -> element(2, {ok, _} = agent_acceptance(InstanceId, C, OpId, rfc3339(Now)))
                          end} || C <- Charters]),
            {ok, NodePub, _} = node_key(),
            NodeId = eagent_sig:id(NodePub),
            Del = case maps:get(<<"delegation">>, Rec, none) of
                      #{<<"statement">> := St} = D ->
                          case binary:split(St, <<"|">>, [global]) of
                              [_, _, NodeId, _, NA] -> case time(NA) - Now > ?RENEW_DAYS * 86400 of
                                                           true -> D;
                                                           false -> new_delegation(InstanceId, NodeId, Now)
                                                       end;
                              _ -> new_delegation(InstanceId, NodeId, Now)
                          end;
                      _ -> new_delegation(InstanceId, NodeId, Now)
                  end,
            Rec1 = Rec#{<<"agent_acceptances">> => Accs, <<"delegation">> => Del},
            _ = case Rec1 =:= Rec of true -> ok; false -> write(InstanceId, Rec1) end,
            Parts = #{grant => maps:get(<<"grant">>, P), operator => maps:get(<<"operator">>, P),
                      attestations => maps:get(<<"attestations">>, P, []),
                      acceptances => maps:values(Accs), delegations => [Del],
                      profile => maps:get(<<"public_profile">>, Rec, #{})},
            bundle(InstanceId, case maps:get(<<"feeds">>, P, none) of none -> Parts; F -> Parts#{feeds => F} end);
        {ok, _} -> {error, bad_record}
    end.

new_delegation(InstanceId, NodeId, Now) ->
    {ok, D} = delegation(InstanceId, NodeId, rfc3339(Now), rfc3339(Now + ?DELEGATION_DAYS * 86400)),
    D.

%% channel_proof(InstanceId, Link, PhoneFp, AgentFp) -> {ok, Item}: the
%% membership proof on one connection (protocol 2.2 §8.1), signed by the
%% instance's key: fvllmp-agent-channel|<signer>|<agent>|<link>|<phone fp>|<agent fp>|<issued_at>.
channel_proof(InstanceId, Link, PhoneFp, AgentFp) ->
    Ok = fun(B, Re) -> is_binary(B) andalso re:run(B, Re) =/= nomatch end,
    case Ok(Link, <<"^[A-Za-z0-9-]{1,80}$">>) andalso Ok(PhoneFp, <<"^[0-9A-F:]{16,200}$">>)
             andalso Ok(AgentFp, <<"^[0-9A-F:]{16,200}$">>) of
        false -> {error, bad_connection_fields};
        true ->
            with_instance(InstanceId, fun(Pub, Priv) ->
                Id = eagent_sig:id(Pub),
                item(<<"fvllmp-agent-channel">>, [Id, Id, Link, PhoneFp, AgentFp, rfc3339(erlang:system_time(second))],
                     Priv, Pub)
            end)
    end.

dir() -> filename:join(os:getenv("AGENTS_DATA_DIR", "data"), "membership").
file(InstanceId) -> filename:join(dir(), binary_to_list(InstanceId) ++ ".json").

write(InstanceId, Rec) ->
    case re:run(InstanceId, <<"^[A-Za-z0-9._-]{1,64}$">>) of
        nomatch -> {error, bad_instance_id};
        _ ->
            ok = filelib:ensure_path(dir()),
            F = file(InstanceId),
            ok = file:write_file(F ++ ".tmp", json:encode(Rec)),
            ok = file:rename(F ++ ".tmp", F)
    end.

rfc3339(S) -> list_to_binary(calendar:system_time_to_rfc3339(S, [{offset, "Z"}])).
time(T) -> try calendar:rfc3339_to_system_time(binary_to_list(T)) catch _:_ -> 0 end.
