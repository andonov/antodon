-module(eagent_proposals_test).
-include_lib("eunit/include/eunit.hrl").

%% Proposals and decisions bound to a hash (formats v0.1 §5), with the real key
%% process. Skipped, saying so, where averato_pq is not built (native/build.sh).

%% averato_pq (the Averato team's library) is not part of eagent (2026-12-17): its tests run only where it is
%% installed, the module as well as its built files; files left from an old build are not enough.
built() -> code:which(averato_pq) =/= non_existing andalso built_files().

built_files() ->
    P = code:priv_dir(agents),
    filelib:is_regular(filename:join(P, "averato-pq-keyd"))
        andalso filelib:is_regular(filename:join(P, "libaverato_pq_nif.so")).

proposals_test_() ->
    case built() of
        false -> ?debugMsg("SKIPPED: averato_pq is not built (native/build.sh)"), [];
        true -> {setup, fun setup/0, fun cleanup/1,
                 fun(_) -> [{"an approver's signed decision acts once", fun approve_once/0},
                            {"refused: not an approver, another hash, forged", fun refused/0},
                            {"refused after the proposal expired", fun expired/0},
                            {"a signed rejection, by a P-256 approver", fun reject_p256/0}] end}
    end.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/proposals_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"},
                                                          {"AGENTS_STATS_DIR", "stats"}]],
    application:set_env(agents, pq_backend, eagent_pq_averato),
    K = "/tmp/eagent-prop-" ++ integer_to_list(erlang:unique_integer([positive])),
    {ok, _} = eagent_keyd:start_link(#{dir => K ++ "/keys", socket => K ++ ".sock"}),
    Pids = [start(M) || M <- [agent_tools, device_profiles, eagent_approvals]],
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"pump-x">>, <<"name">> => <<"Pump X">>,
                                            <<"owner">> => #{<<"name">> => <<"Peter">>}}),
    {Dir, K, Pids}.

cleanup({Dir, K, Pids}) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    eagent_keyd:stop(),
    application:unset_env(agents, pq_backend),
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_STATS_DIR"]],
    os:cmd("rm -rf " ++ K), file:del_dir_r(Dir).

start(M) ->
    case whereis(M) of undefined -> ok; Old -> catch gen_server:stop(Old) end,
    {ok, Pid} = case M of agent_tools -> agent_tools:start_link(#{}); _ -> M:start_link() end,
    unlink(Pid), Pid.

t(S) -> list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second) + S, [{offset, "Z"}])).

body() -> #{<<"action">> => <<"Inspect XV-308's actuator air filter; cycle XV-308 twice">>,
            <<"target">> => <<"pump-x">>, <<"parameters">> => #{<<"cycles">> => 2},
            <<"rationale">> => <<"XV-308 stuck at 62 %">>, <<"impact">> => <<"5 minutes, no production loss">>}.

%% A proposal request, signed: {ApprovalId, AgentId, Sha}.
proposal(Exp) ->
    {ok, #{id := Id}} = eagent_approvals:request(#{instance => <<"pump-x">>, kind => proposal,
                                                    summary => <<"cycle XV-308">>, action => #{}}),
    {ok, #{<<"statement">> := St}} = eagent_proposals:sign(Id, <<"pump-x">>, body(), Exp),
    [_, Agent, Id, Sha, _, Exp] = binary:split(St, <<"|">>, [global]),
    {Id, Agent, Sha}.

approver(Name, Alg) ->
    {ok, Pub, Priv} = case eagent_keyd:pub(Name) of
                          {ok, P, _} -> {ok, P, {keyd, Name}};
                          _ -> eagent_sig:keygen(Alg, Name)
                      end,
    {Pub, Priv}.

decision({Pub, Priv}, Agent, Id, Sha, D) ->
    {ok, Item} = eagent_membership:item(<<"fvllmp-decision">>, [eagent_sig:id(Pub), Agent, Id, Sha, D, t(0)], Priv, Pub),
    Item.

approve_once() ->
    {Id, Agent, Sha} = proposal(t(3600)),
    Peter = approver(<<"peter">>, ed25519),
    PId = eagent_sig:id(element(1, Peter)),
    {ok, A} = eagent_proposals:decide_signed(Id, decision(Peter, Agent, Id, Sha, <<"approve">>), [PId]),
    ?assertEqual(<<"approved">>, maps:get(status, A)),
    ?assertEqual(PId, maps:get(decided_by, A, PId)),
    ?assertMatch(#{<<"statement">> := <<"fvllmp-decision|", _/binary>>}, maps:get(signed_decision, A)),
    %% once only
    ?assertMatch({error, {not_pending, _}},
                 eagent_proposals:decide_signed(Id, decision(Peter, Agent, Id, Sha, <<"approve">>), [PId])).

refused() ->
    {Id, Agent, Sha} = proposal(t(3600)),
    Peter = approver(<<"peter">>, ed25519),
    Mallory = approver(<<"mallory">>, ed25519),
    PId = eagent_sig:id(element(1, Peter)),
    ?assertEqual({error, not_an_approver},
                 eagent_proposals:decide_signed(Id, decision(Mallory, Agent, Id, Sha, <<"approve">>), [PId])),
    ?assertEqual({error, another_proposal_hash},
                 eagent_proposals:decide_signed(Id, decision(Peter, Agent, Id, binary:copy(<<"0">>, 64), <<"approve">>), [PId])),
    D = decision(Peter, Agent, Id, Sha, <<"approve">>),
    <<X, R/binary>> = base64:decode(maps:get(<<"ml_dsa_sig">>, D)),
    ?assertMatch({error, {signature, _}},
                 eagent_proposals:decide_signed(Id, D#{<<"ml_dsa_sig">> := base64:encode(<<(X bxor 1), R/binary>>)}, [PId])),
    ?assertMatch({ok, #{status := <<"pending">>}}, eagent_approvals:get(Id)).

expired() ->
    {Id, Agent, Sha} = proposal(t(-600)),
    Peter = approver(<<"peter">>, ed25519),
    PId = eagent_sig:id(element(1, Peter)),
    ?assertEqual({error, decided_after_expiry},
                 eagent_proposals:decide_signed(Id, decision(Peter, Agent, Id, Sha, <<"approve">>), [PId])).

reject_p256() ->
    {Id, Agent, Sha} = proposal(t(3600)),
    Ana = approver(<<"ana-p256">>, ecdsa_p256),
    AId = eagent_sig:id(element(1, Ana)),
    {ok, A} = eagent_proposals:decide_signed(Id, decision(Ana, Agent, Id, Sha, <<"reject">>), [AId]),
    ?assertEqual(<<"rejected">>, maps:get(status, A)).
