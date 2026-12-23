%% eagent_proposals: proposals and decisions bound to a hash (the agent
%% network's formats v0.1 §5; the specification's POL-005 to POL-007).
%%
%% An agent proposes; a person decides. The proposal is signed by the agent's
%% instance key over the SHA-256 of its body (JCS): what to do, to what, with
%% which parameters, why, and its impact. A decision counts only if it is
%% signed by an approver's own hybrid key, names this agent and proposal, binds
%% the same hash, was made before the proposal expired, and is the first one:
%% the agent acts once, on exactly what was approved. A material change is a
%% new proposal, with a new hash.
%%
%%   fvllmp-proposal|<agent_id>|<proposal_id>|<proposal_sha256>|<issued_at>|<expires_at>
%%   fvllmp-decision|<approver_id>|<agent_id>|<proposal_id>|<proposal_sha256>|<approve or reject>|<decided_at>
-module(eagent_proposals).

-export([sign/4, decide_signed/3, check_decision/2, check_item/2]).

-define(SKEW, 60).

%% sign(ApprovalId, Instance, Body, ExpiresAt) -> {ok, Item}: the signed
%% proposal of an approval request (eagent_approvals, kind proposal), kept on
%% the request with its hash and expiry.
sign(ApprId, Instance, Body, ExpiresAt) ->
    case eagent_membership:instance_key(Instance) of
        {ok, Pub, Priv} ->
            Sha = eagent_jcs:sha256_hex(Body),
            Fields = [eagent_sig:id(Pub), ApprId, Sha, now_rfc3339(), ExpiresAt],
            case eagent_membership:item(<<"fvllmp-proposal">>, Fields, Priv, Pub, Body) of
                {ok, Item} ->
                    {ok, _} = eagent_approvals:annotate(ApprId, #{signed_proposal => Item, proposal_sha256 => Sha,
                                                                  proposal_expires_at => ExpiresAt,
                                                                  agent_id => eagent_sig:id(Pub)}),
                    {ok, Item};
                E -> E
            end;
        E -> E
    end.

%% decide_signed(ApprovalId, DecisionItem, Approvers) -> {ok, Approval} |
%% {error, Why}: a signed decision on a signed proposal, checked, then
%% recorded once (a second decision finds the request no longer pending).
decide_signed(ApprId, Item, Approvers) ->
    case eagent_approvals:get(ApprId) of
        {ok, #{kind := <<"proposal">>, proposal_sha256 := Sha, proposal_expires_at := Exp, agent_id := Agent}} ->
            Expect = #{agent_id => Agent, proposal_id => ApprId, sha => Sha, expires_at => Exp,
                       approvers => Approvers, now => erlang:system_time(second)},
            case check_decision(Item, Expect) of
                {ok, Decision, Approver} ->
                    case eagent_approvals:decide(ApprId, Decision, Approver, <<"signed decision">>) of
                        {ok, _} -> eagent_approvals:annotate(ApprId, #{signed_decision => Item});
                        E -> E
                    end;
                E -> E
            end;
        {ok, #{kind := <<"proposal">>}} -> {error, not_a_signed_proposal};
        {ok, _} -> {error, not_a_proposal};
        not_found -> {error, not_found}
    end.

%% check_decision(Item, Expect) -> {ok, approve | reject, ApproverId} | {error, Why}.
check_decision(Item, #{agent_id := Agent, proposal_id := Id, sha := Sha, expires_at := Exp,
                       approvers := Approvers, now := Now}) ->
    case check_item(Item, <<"fvllmp-decision">>) of
        {ok, Signer, [ApproverId, A, P, S, D, DecidedAt]} ->
            Decided = time(DecidedAt),
            if
                ApproverId =/= Signer -> {error, approver_not_the_signer};
                A =/= Agent -> {error, another_agent};
                P =/= Id -> {error, another_proposal};
                S =/= Sha -> {error, another_proposal_hash};
                D =/= <<"approve">>, D =/= <<"reject">> -> {error, bad_decision};
                Decided =:= error -> {error, bad_time};
                Decided > Now + ?SKEW -> {error, decided_in_the_future};
                true ->
                    case time(Exp) of
                        error -> {error, bad_time};
                        E when Decided > E + ?SKEW -> {error, decided_after_expiry};
                        _ ->
                            case lists:member(ApproverId, Approvers) of
                                true -> {ok, binary_to_existing_atom(D), ApproverId};
                                false -> {error, not_an_approver}
                            end
                    end
            end;
        {ok, _, _} -> {error, bad_statement};
        E -> E
    end.

%% check_item(Item, Tag) -> {ok, Signer, Fields} | {error, Why}: a signed item
%% (formats §1.3): its identity recomputed from its keys, both signatures.
check_item(#{<<"statement">> := St, <<"signer">> := Signer, <<"classical">> := C,
             <<"classical_pub">> := CP, <<"ml_dsa_pub">> := QP,
             <<"classical_sig">> := CS, <<"ml_dsa_sig">> := QS}, Tag) ->
    try
        Pub = #{classical => {alg(C), base64:decode(CP)}, pq => base64:decode(QP)},
        [Tag | Fields] = binary:split(St, <<"|">>, [global]),
        case eagent_sig:id(Pub) of
            Signer ->
                case eagent_sig:verify(Tag, Fields, Pub, #{classical => base64:decode(CS), pq => base64:decode(QS)}) of
                    ok -> {ok, Signer, Fields};
                    {error, Why} -> {error, {signature, Why}}
                end;
            _ -> {error, signer_mismatch}
        end
    catch _:_ -> {error, bad_item}
    end;
check_item(_, _) ->
    {error, bad_item}.

alg(<<"ed25519">>) -> ed25519;
alg(<<"ecdsa-p256">>) -> ecdsa_p256.

time(T) ->
    try calendar:rfc3339_to_system_time(binary_to_list(T)) catch _:_ -> error end.

now_rfc3339() ->
    list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}])).
