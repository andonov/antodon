-module(eagent_jobs_test).
-include_lib("eunit/include/eunit.hrl").

%% Jobs: run, finish, fail, crash; seen only by their owner; at most four running per instance.

jobs_test_() ->
    {setup,
     fun() -> {ok, Pid} = eagent_jobs:start_link(), unlink(Pid), Pid end,
     fun(Pid) -> exit(Pid, kill) end,
     [fun done_and_owner/0, fun failed_and_crashed/0, fun busy/0]}.

wait(I, O, Id) ->
    wait(I, O, Id, 100).
wait(I, O, Id, 0) -> eagent_jobs:get(I, O, Id);
wait(I, O, Id, N) ->
    case eagent_jobs:get(I, O, Id) of
        {ok, #{status := running}} -> timer:sleep(20), wait(I, O, Id, N - 1);
        Other -> Other
    end.

done_and_owner() ->
    {ok, Id} = eagent_jobs:start(<<"pm">>, <<"team">>, fun() -> {ok, #{reply => <<"plan">>}} end, #{requester => <<"r">>}),
    {ok, J} = wait(<<"pm">>, <<"team">>, Id),
    ?assertMatch(#{status := done, result := #{reply := <<"plan">>}, requester := <<"r">>, finished_at := _}, J),
    ?assertEqual({error, not_found}, eagent_jobs:get(<<"pm">>, <<"other-team">>, Id)),
    ?assertEqual({error, not_found}, eagent_jobs:get(<<"other-instance">>, <<"team">>, Id)),
    [L] = [X || X <- eagent_jobs:list(<<"pm">>, <<"team">>), maps:get(id, X) =:= Id],
    ?assertNot(maps:is_key(result, L)),
    ?assertEqual([], eagent_jobs:list(<<"pm">>, <<"other-team">>)).

failed_and_crashed() ->
    {ok, A} = eagent_jobs:start(<<"pm">>, <<"t">>, fun() -> {error, timeout} end, #{}),
    {ok, B} = eagent_jobs:start(<<"pm">>, <<"t">>, fun() -> error(boom) end, #{}),
    ?assertMatch({ok, #{status := failed, error := timeout}}, wait(<<"pm">>, <<"t">>, A)),
    ?assertMatch({ok, #{status := failed, error := {crashed, _}}}, wait(<<"pm">>, <<"t">>, B)).

busy() ->
    Self = self(),
    Hold = fun() -> Self ! {started, self()}, receive go -> {ok, done} end end,
    Ids = [element(2, eagent_jobs:start(<<"busy">>, <<"t">>, Hold, #{})) || _ <- lists:seq(1, 4)],
    Pids = [receive {started, P} -> P after 2000 -> error(no_start) end || _ <- Ids],
    ?assertEqual({error, busy}, eagent_jobs:start(<<"busy">>, <<"t">>, Hold, #{})),
    ?assertMatch({ok, _}, eagent_jobs:start(<<"another">>, <<"t">>, fun() -> {ok, x} end, #{})),
    [P ! go || P <- Pids],
    [?assertMatch({ok, #{status := done}}, wait(<<"busy">>, <<"t">>, Id)) || Id <- Ids],
    ?assertMatch({ok, _}, eagent_jobs:start(<<"busy">>, <<"t">>, fun() -> {ok, x} end, #{})).
