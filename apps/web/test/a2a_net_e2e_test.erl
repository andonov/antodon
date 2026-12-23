-module(a2a_net_e2e_test).
-include_lib("eunit/include/eunit.hrl").

%% Agent to agent between two eagent members, end to end over HTTP: the
%% caller (eagent_a2a_call) and the target (a2a_handler's network endpoint,
%% eagent_a2a_net), with real hybrid keys in the key process, real
%% memberships admitted by the shared verifier, a fresh operator feed, the
%% session key and the receipt. Only the model is mocked. Skipped, saying so,
%% where averato_pq is not built (native/build.sh).

-define(L, a2a_net_e2e_listener).
-define(V1, <<"9ec14806151afae3aa51a8861ca4788cfe39727d32c22fab8d1f92f30daae3eb">>).

%% averato_pq (the Averato team's library) is not part of eagent (2026-12-17): its tests run only where it is
%% installed, the module as well as its built files; files left from an old build are not enough.
built() -> code:which(averato_pq) =/= non_existing andalso built_files().

built_files() ->
    P = code:priv_dir(agents),
    lists:all(fun(F) -> filelib:is_regular(filename:join(P, F)) end, ["averato-pq-keyd", "libaverato_pq_nif.so"]).

e2e_test_() ->
    case built() of
        false -> ?debugMsg("SKIPPED: averato_pq is not built (native/build.sh)"), [];
        true ->
            {setup, fun setup/0, fun cleanup/1,
             fun(W) -> [{timeout, 120, {N, fun() -> F(W) end}} || {N, F} <- [
                 {"a member calls another: answered, with a checked receipt", fun answered/1},
                 {"the bundle once, then its hash; again when the target forgot it", fun bundle_once/1},
                 {"not allowed to call, or not a member: nothing is sent", fun not_allowed/1},
                 {"a receipt that doesn't match the answer: refused", fun bad_receipt/1},
                 {"the call_agent tool: only an agent the owner listed", fun tool/1}]] end}
    end.

setup() ->
    T = "/tmp/eagent-a2a-e2e-" ++ integer_to_list(erlang:unique_integer([positive])),
    ok = filelib:ensure_path(T),
    os:putenv("AGENTS_DATA_DIR", T ++ "/data"), os:putenv("AGENTS_PROFILES_DIR", T ++ "/profiles"),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    application:set_env(agents, pq_backend, eagent_pq_averato),
    {ok, _} = eagent_keyd:start_link(#{dir => T ++ "/keys", socket => T ++ ".sock"}),
    [catch gen_server:stop(N) || N <- [agent_tools, device_profiles, eagent_jobs, eagent_a2a_net], whereis(N) =/= undefined],
    [begin {ok, P} = F(), unlink(P) end || F <- [fun() -> agent_tools:start_link(#{}) end, fun device_profiles:start_link/0,
                                                 fun eagent_jobs:start_link/0, fun eagent_a2a_net:start_link/0,
                                                 fun() -> eagent_revocations:start_link(#{dir => T ++ "/feeds", mirrors => []}) end]],
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"e2e-target">>, <<"name">> => <<"Pump P-301">>, <<"kind">> => <<"device">>}),
    meck:new(eagent_chat, [passthrough, no_link]),
    meck:expect(eagent_chat, chat, fun(<<"e2e-target">>, Msg, _) -> {ok, #{reply => <<"P-301 heard: ", Msg/binary>>}} end),
    {ok, OpPub, OpPriv} = eagent_sig:keygen(ed25519, <<"e2e-op">>),
    {ok, IsPub, IsPriv} = eagent_sig:keygen(ed25519, <<"e2e-issuer">>),
    os:putenv("EAGENT_A2A_ISSUERS", binary_to_list(eagent_sig:id(IsPub))),
    {ok, Feed} = eagent_keyd:feed(<<"e2e-op">>, [], 900),
    ok = eagent_revocations:offer(Feed),
    [member(I, Sc, {OpPub, OpPriv}, {IsPub, IsPriv}) || {I, Sc} <- [{<<"e2e-target">>, [<<"a2a:serve">>]},
                                                                    {<<"e2e-caller">>, [<<"a2a:call">>]},
                                                                    {<<"e2e-quiet">>, [<<"dm">>]}]],
    Routes = [{"/averato-agent/v1/agents/:agent/a2a", a2a_handler, {network, eagent_a2a_net}}],
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', Routes}])}}),
    Url = <<"http://127.0.0.1:", (integer_to_binary(ranch:get_port(?L)))/binary, "/averato-agent/v1/agents/e2e-target/a2a">>,
    #{dir => T, target => #{id => id_of(<<"e2e-target">>), url => Url}}.

cleanup(#{dir := T}) ->
    cowboy:stop_listener(?L), meck:unload(),
    [catch gen_server:stop(N) || N <- [eagent_revocations, eagent_a2a_net, eagent_jobs, device_profiles, agent_tools]],
    eagent_keyd:stop(), application:unset_env(agents, pq_backend),
    [os:unsetenv(V) || V <- ["AGENTS_DATA_DIR", "AGENTS_PROFILES_DIR", "EAGENT_A2A_ISSUERS"]],
    os:cmd("rm -rf " ++ T).

member(Inst, Scopes, {OpPub, OpPriv}, {IsPub, IsPriv}) ->
    Terms = #{<<"class">> => <<"owner-agent">>, <<"scopes">> => Scopes, <<"max_delegation_depth">> => 3,
              <<"operator_accepts">> => ?V1},
    {ok, G} = eagent_membership:grant({OpPub, OpPriv}, id_of(Inst), Terms, t(-3600), t(86400), #{}),
    {ok, OA} = eagent_membership:operator_acceptance({OpPub, OpPriv}, ?V1, t(-3600), <<"Op">>, #{}),
    {ok, At} = eagent_membership:attestation({IsPub, IsPriv}, eagent_sig:id(OpPub), <<"Op">>, <<"fvllmp-owner">>,
                                             t(-3600), t(86400), #{}),
    ok = eagent_membership:store(Inst, #{<<"grant">> => G, <<"operator">> => eagent_membership:operator(OpPub, [OA]),
                                         <<"attestations">> => [At]}).

id_of(Inst) -> {ok, P, _} = eagent_membership:instance_key(Inst), eagent_sig:id(P).

t(S) -> list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second) + S, [{offset, "Z"}])).

answered(#{target := Tg}) ->
    {ok, #{answer := A, state := <<"completed">>, receipt := R}} =
        eagent_a2a_call:call(<<"e2e-caller">>, Tg, <<"what's your pressure?">>, #{}),
    ?assertEqual(<<"P-301 heard: what's your pressure?">>, A),
    {ok, Signer, _} = eagent_proposals:check_item(R, <<"fvllmp-a2a-receipt">>),
    ?assertEqual(maps:get(id, Tg), Signer),
    %% the target's task was run as the caller's
    [Req | _] = [R0 || {_, {eagent_chat, chat, [_, <<"what's your pressure?">>, #{requester := R0}]}, _} <- meck:history(eagent_chat)],
    ?assertEqual(id_of(<<"e2e-caller">>), Req).

bundle_once(#{target := Tg}) ->
    meck:new(httpc, [passthrough, unstick, no_link]),
    try
        {ok, _} = eagent_a2a_call:call(<<"e2e-caller">>, Tg, <<"one">>, #{}),
        {ok, _} = eagent_a2a_call:call(<<"e2e-caller">>, Tg, <<"two">>, #{}),
        Sent = fun() -> [maps:keys(maps:get(<<"fvllmp">>, maps:get(<<"metadata">>, maps:get(<<"params">>, jsx:decode(B, [return_maps])))))
                         || {_, {httpc, request, [post, {_, _, _, B}, _, _]}, _} <- meck:history(httpc)] end,
        [_, Last] = lists:nthtail(length(Sent()) - 2, Sent()),
        ?assertEqual([<<"bundle_sha256">>, <<"request">>], lists:sort(Last)),
        %% the target forgets the callers it checked: the caller sends its bundle again, once
        ets:delete_all_objects(eagent_a2a_net_bundles),
        meck:reset(httpc),
        {ok, #{answer := <<"P-301 heard: three">>}} = eagent_a2a_call:call(<<"e2e-caller">>, Tg, <<"three">>, #{}),
        ?assertMatch([[<<"bundle_sha256">>, <<"request">>], [<<"bundle">>, <<"request">>, <<"session_key">>]],
                     [lists:sort(K) || K <- Sent()])
    after
        meck:unload(httpc)
    end.

not_allowed(#{target := Tg}) ->
    meck:new(httpc, [passthrough, unstick, no_link]),
    try
        ?assertEqual({error, not_allowed}, eagent_a2a_call:call(<<"e2e-quiet">>, Tg, <<"x">>, #{})),
        ?assertEqual({error, not_a_member}, eagent_a2a_call:call(<<"nobody">>, Tg, <<"x">>, #{})),
        ?assertEqual({error, too_deep}, eagent_a2a_call:call(<<"e2e-caller">>, Tg, <<"x">>, #{depth => 4})),
        %% local-only (the default): a target at a public address isn't reached
        ?assertMatch({error, {non_local_endpoint, _}},
                     eagent_a2a_call:call(<<"e2e-caller">>, Tg#{url => <<"https://1.1.1.1/a2a">>}, <<"x">>, #{})),
        ?assertEqual([], [x || {_, {httpc, request, _}, _} <- meck:history(httpc)])
    after
        meck:unload(httpc)
    end.

bad_receipt(#{target := Tg}) ->
    meck:new(eagent_a2a_net, [passthrough, no_link]),
    try
        %% the target signs a receipt over other artifacts than it answers with
        meck:expect(eagent_a2a_net, receipt, fun(I, C, Task, RSha, _Arts, St) ->
                        meck:passthrough([I, C, Task, RSha, [#{<<"parts">> => [#{<<"text">> => <<"other">>}]}], St]) end),
        ?assertEqual({error, receipt_does_not_match}, eagent_a2a_call:call(<<"e2e-caller">>, Tg, <<"y">>, #{}))
    after
        meck:unload(eagent_a2a_net)
    end.

tool(#{target := #{id := TId, url := Url}}) ->
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"e2e-caller">>, <<"name">> => <<"Caller">>, <<"kind">> => <<"person">>,
                                            <<"tools">> => [<<"call_agent">>],
                                            <<"a2a_targets">> => [#{<<"name">> => <<"P-301">>, <<"id">> => TId, <<"url">> => Url}]}),
    put(eagent_agent_id, <<"profile-e2e-caller">>),
    try
        {ok, #{<<"answer">> := <<"P-301 heard: your state?">>, <<"receipt">> := <<"checked">>}} =
            eagent_averato_tools:tool(call_agent, #{<<"agent">> => <<"p-301">>, <<"question">> => <<"your state?">>}),
        {error, E} = eagent_averato_tools:tool(call_agent, #{<<"agent">> => <<"someone">>, <<"question">> => <<"x">>}),
        ?assertNotEqual(nomatch, binary:match(E, <<"listed: P-301">>)),
        %% a target list the profile refuses
        ?assertMatch({error, _}, device_profiles:put_profile(#{<<"id">> => <<"e2e-caller">>, <<"name">> => <<"Caller">>,
                                                               <<"kind">> => <<"person">>,
                                                               <<"a2a_targets">> => [#{<<"name">> => <<"x">>, <<"id">> => <<"bob">>,
                                                                                       <<"url">> => Url}]}))
    after
        erase(eagent_agent_id)
    end.
