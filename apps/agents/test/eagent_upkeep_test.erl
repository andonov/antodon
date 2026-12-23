-module(eagent_upkeep_test).
-include_lib("eunit/include/eunit.hrl").

%% eagent_upkeep: an agent whose grant, operator feed and witness delegation
%% end soon: the owner warned for each, once a day; status/1 gives the dates.
%% Real keys in the key process; skipped where averato_pq isn't built.

-define(V1, <<"9ec14806151afae3aa51a8861ca4788cfe39727d32c22fab8d1f92f30daae3eb">>).

%% averato_pq (the Averato team's library) is not part of eagent (2026-12-17): its tests run only where it is
%% installed, the module as well as its built files; files left from an old build are not enough.
built() -> code:which(averato_pq) =/= non_existing andalso built_files().

built_files() -> filelib:is_regular(filename:join(code:priv_dir(agents), "averato-pq-keyd")).

upkeep_test_() ->
    case built() of
        false -> ?debugMsg("SKIPPED: averato_pq is not built (native/build.sh)"), [];
        true -> {timeout, 120, fun upkeep/0}
    end.

ts(S) -> list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second) + S, [{offset, "Z"}])).

upkeep() ->
    T = "/tmp/eagent-upkeep-" ++ integer_to_list(erlang:unique_integer([positive])),
    ok = filelib:ensure_path(T),
    os:putenv("AGENTS_DATA_DIR", T ++ "/data"),
    application:set_env(agents, pq_backend, eagent_pq_averato),
    {ok, _} = eagent_keyd:start_link(#{dir => T ++ "/keys", socket => T ++ ".sock"}),
    {ok, Rev} = eagent_revocations:start_link(#{dir => T ++ "/feeds", mirrors => []}), unlink(Rev),
    {ok, Up} = eagent_upkeep:start_link(), unlink(Up),
    try
        {ok, OpPub, OpPriv} = eagent_sig:keygen(ed25519, <<"upkeep-op">>),
        OpId = eagent_sig:id(OpPub),
        {ok, AgPub, _} = eagent_membership:instance_key(<<"up-agent">>),
        Terms = #{<<"class">> => <<"owner-agent">>, <<"scopes">> => [<<"dm">>], <<"operator_accepts">> => ?V1},
        %% the grant ends in 5 days
        {ok, G} = eagent_membership:grant({OpPub, OpPriv}, eagent_sig:id(AgPub), Terms, ts(-60), ts(5 * 86400), #{}),
        {ok, OA} = eagent_membership:operator_acceptance({OpPub, OpPriv}, ?V1, ts(-60), <<"Op">>, #{}),
        ok = eagent_membership:store(<<"up-agent">>, #{<<"grant">> => G, <<"operator">> => eagent_membership:operator(OpPub, [OA])}),
        %% the witness delegation ends in 3 days
        {ok, D} = eagent_membership:item(<<"fvllmp-feed-freshness">>,
                                         [OpId, <<"did:fvllmp:", (binary:copy(<<"b">>, 64))/binary>>, ts(-60), ts(3 * 86400)],
                                         OpPriv, OpPub),
        ok = eagent_membership:set_witness(<<"up-agent">>, #{<<"delegation">> => D,
                                                              <<"mirrors">> => [<<"https://mirror.example/agent-network">>]}),
        %% the operator's feed (the key process signs it for at most a day: within the 14 days' warning)
        {ok, Feed} = eagent_keyd:feed(<<"upkeep-op">>, [], 86400),
        ok = eagent_revocations:offer(Feed),
        #{grant := #{days_left := G5}, feed := #{days_left := F10}, witness := #{days_left := W3}} =
            eagent_upkeep:status(<<"up-agent">>),
        ?assertEqual({5, 3}, {G5, W3}),
        ?assert(F10 >= 0 andalso F10 =< 1),
        %% all three within their warning periods: warned once each
        Ws = eagent_upkeep:check(),
        ?assertEqual([feed, grant, witness], lists:sort([K || #{instance := <<"up-agent">>, kind := K} <- Ws])),
        %% the same day again: not again
        ?assertEqual([], [W || #{instance := <<"up-agent">>} = W <- eagent_upkeep:check()]),
        %% four days later: the grant (1 day left) and the feed again, the witness ended
        Later = erlang:system_time(second) + 4 * 86400,
        ?assertEqual([feed, grant, witness], lists:sort([K || #{instance := <<"up-agent">>, kind := K} <- eagent_upkeep:check(Later)])),
        %% the grant and the delegation far from their ends: not warned for (the feed still is)
        {ok, G2} = eagent_membership:grant({OpPub, OpPriv}, eagent_sig:id(AgPub), Terms, ts(-60), ts(300 * 86400), #{}),
        ok = eagent_membership:store(<<"up-agent">>, #{<<"grant">> => G2, <<"operator">> => eagent_membership:operator(OpPub, [OA])}),
        ok = eagent_membership:set_witness(<<"up-agent">>, null),
        ?assertEqual([], [K || #{instance := <<"up-agent">>, kind := K} <- eagent_upkeep:check(), K =/= feed]),
        #{witness := null} = eagent_upkeep:status(<<"up-agent">>)
    after
        catch gen_server:stop(eagent_upkeep), catch eagent_revocations:stop(), eagent_keyd:stop(),
        application:unset_env(agents, pq_backend), os:unsetenv("AGENTS_DATA_DIR"), os:cmd("rm -rf " ++ T)
    end.
