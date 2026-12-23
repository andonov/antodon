-module(eagent_freshness_test).
-include_lib("eunit/include/eunit.hrl").

%% Feed freshness by independent witnesses (formats v0.2 §3, as built by the
%% Averato team after PROPOSAL_FEED_FRESHNESS.md), through eagent's own
%% verifier (averato_pq's NIF, as eagent calls it): the 14 admission cases of
%% their FRESHNESS_VECTORS_v1.json, each with its feeds, witnesses' statements
%% and quorum, reach their expected outcome. Skipped where averato_pq isn't
%% built (native/build.sh).

%% averato_pq (the Averato team's library) is not part of eagent (2026-12-17): its tests run only where it is
%% installed, the module as well as its built files; files left from an old build are not enough.
built() -> code:which(averato_pq) =/= non_existing andalso built_files().

built_files() -> filelib:is_regular(filename:join(code:priv_dir(agents), "libaverato_pq_nif.so")).

freshness_test_() ->
    case built() of
        false -> ?debugMsg("SKIPPED: averato_pq is not built (native/build.sh)"), [];
        true ->
            {ok, B} = file:read_file(filename:join(code:lib_dir(agents), "test/fixtures/freshness-v1.json")),
            #{<<"policy">> := P, <<"bundle">> := Bundle, <<"cases">> := Cases} = json:decode(B),
            [{binary_to_list(N), fun() ->
                  Policy = P#{<<"feeds">> => Feeds, <<"fresh">> => Fresh, <<"freshness_quorum">> => Q},
                  Got = case averato_pq:check_bundle(Bundle, Policy) of
                            {ok, _} -> <<"admitted">>;
                            {error, Why} -> Why
                        end,
                  ?assertEqual(Expect, Got)
              end} || #{<<"name">> := N, <<"feeds">> := Feeds, <<"fresh">> := Fresh, <<"quorum">> := Q0,
                        <<"expect">> := Expect} <- Cases,
                      Q <- [case Q0 of I when is_integer(I) -> I; Bin -> binary_to_integer(Bin) end]]
    end.

%% The same cases through eagent's own holder: each case's feeds and
%% witnesses' statements offered to eagent_revocations (as from a mirror),
%% and the policy made from what it keeps (feeds/0, fresh/0), as the A2A
%% target's is: the same outcomes.
held_test_() ->
    case built() of
        false -> [];
        true ->
            {ok, B} = file:read_file(filename:join(code:lib_dir(agents), "test/fixtures/freshness-v1.json")),
            #{<<"policy">> := P, <<"bundle">> := Bundle, <<"cases">> := Cases} = json:decode(B),
            {setup, fun() -> application:set_env(agents, pq_backend, eagent_pq_averato) end,
             fun(_) -> application:unset_env(agents, pq_backend) end,
             [{binary_to_list(N), fun() ->
                   Dir = "/tmp/eagent-fresh-" ++ integer_to_list(erlang:unique_integer([positive])),
                   {ok, Pid} = eagent_revocations:start_link(#{dir => Dir, mirrors => []}),
                   unlink(Pid),
                   try
                       [_ = eagent_revocations:offer(F) || F <- Feeds],
                       [_ = eagent_revocations:offer_fresh(X) || X <- Fresh],
                       Policy = P#{<<"feeds">> => eagent_revocations:feeds(), <<"fresh">> => eagent_revocations:fresh(),
                                   <<"freshness_quorum">> => Q},
                       Got = case averato_pq:check_bundle(Bundle, Policy) of {ok, _} -> <<"admitted">>; {error, W} -> W end,
                       ?assertEqual(Expect, Got)
                   after
                       eagent_revocations:stop(), os:cmd("rm -rf " ++ Dir)
                   end
               end} || #{<<"name">> := N, <<"feeds">> := Feeds, <<"fresh">> := Fresh, <<"quorum">> := Q0,
                         <<"expect">> := Expect} <- Cases,
                       Q <- [case Q0 of I when is_integer(I) -> I; Bin -> binary_to_integer(Bin) end]]}
    end.
