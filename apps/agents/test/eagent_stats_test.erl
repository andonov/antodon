%%% eagent_stats_test.erl — the dashboard's figures from recorded runs
-module(eagent_stats_test).
-include_lib("eunit/include/eunit.hrl").

percentile_test() ->
    ?assertEqual(null, eagent_stats:percentile([], 50)),
    ?assertEqual(7, eagent_stats:percentile([7], 95)),
    ?assertEqual(3, eagent_stats:percentile([5, 1, 3, 2, 4], 50)),
    ?assertEqual(5, eagent_stats:percentile([5, 1, 3, 2, 4], 95)).

bucket_test() ->
    ?assertEqual(120_000, eagent_stats:bucket_ms(3_600_000)),
    ?assertEqual(3_600_000, eagent_stats:bucket_ms(86_400_000)),
    ?assertEqual(21_600_000, eagent_stats:bucket_ms(7 * 86_400_000)),
    ?assertEqual(86_400_000, eagent_stats:bucket_ms(30 * 86_400_000)).

summary_test_() ->
    {setup,
     fun() ->
         Dir = filename:join(element(2, file:get_cwd()),
                             "_build/test/stats_" ++ integer_to_list(erlang:unique_integer([positive]))),
         os:putenv("AGENTS_STATS_DIR", Dir),
         {ok, Pid} = eagent_stats:start_link(), unlink(Pid),
         Now = erlang:system_time(millisecond),
         Row = fun(Inst, Path, Ms, Extra) ->
                   maps:merge(#{instance => Inst, kind => <<"device">>, path => Path, escalated => false,
                                escalated_reason => null, duration_ms => Ms, model_ms => null,
                                procedure => null, learned => null, run_id => null, error => false,
                                ts => Now - 60_000}, Extra)
               end,
         [eagent_stats:record(R) || R <- [
             Row(<<"pump-1">>, fast, 5, #{}),
             Row(<<"pump-1">>, fast, 9, #{}),
             Row(<<"pump-1">>, deep, 2000, #{model_ms => 1800}),
             Row(<<"pump-1">>, deep, 3000, #{model_ms => 2500, escalated => true,
                                              escalated_reason => <<"abnormal value">>}),
             Row(<<"ana">>, deep, 4000, #{error => true}),
             Row(<<"pump-1">>, fast, 7, #{ts => Now - 2 * 86_400_000})]],   %% outside 24 h
         _ = sys:get_state(eagent_stats),                                  %% the casts are in
         Dir
     end,
     fun(Dir) -> gen_server:stop(eagent_stats), os:unsetenv("AGENTS_STATS_DIR"), file:del_dir_r(Dir) end,
     [fun totals_and_latency/0, fun per_instance/0, fun one_instance/0]}.

totals_and_latency() ->
    S = eagent_stats:summary(#{window_ms => 86_400_000}),
    ?assertMatch(#{runs := 5, fast := 2, deep := 3, escalated := 1, errors := 1}, maps:get(totals, S)),
    %% local share is of the answered runs (the failed one is not an answer)
    ?assertEqual(0.5, maps:get(local_share, maps:get(totals, S))),
    #{fast := Fast, deep := Deep, model := Model} = maps:get(latency, S),
    ?assertMatch(#{count := 2, p50 := 5, p95 := 9}, Fast),
    ?assertMatch(#{count := 2, p50 := 2000}, Deep),          %% the failed run left out
    ?assertMatch(#{p50 := 1800}, Model),
    ?assertEqual([#{reason => <<"abnormal value">>, count => 1}], maps:get(escalations, S)),
    Series = maps:get(series, S),
    ?assertEqual(5, lists:sum([F + D || #{fast := F, deep := D} <- Series])),
    ?assert(length(Series) >= 24).

per_instance() ->
    #{instances := Insts} = eagent_stats:summary(#{window_ms => 86_400_000}),
    [Pump] = [I || #{id := <<"pump-1">>} = I <- Insts],
    ?assertMatch(#{runs := 4, fast := 2, deep := 2, local_share := 0.5, fast_p50 := 5}, Pump),
    ?assertEqual([<<"pump-1">>, <<"ana">>], [Id || #{id := Id} <- Insts]).   %% busiest first

one_instance() ->
    S = eagent_stats:summary(#{window_ms => 86_400_000, instance => <<"ana">>}),
    ?assertMatch(#{runs := 1, errors := 1, local_share := null}, maps:get(totals, S)),
    ?assertEqual(<<"ana">>, maps:get(instance, S)),
    %% a week back includes the old run
    W = eagent_stats:summary(#{window_ms => 7 * 86_400_000, instance => <<"pump-1">>}),
    ?assertMatch(#{runs := 5, fast := 3}, maps:get(totals, W)),
    %% the figures encode as JSON as they are
    ?assert(is_binary(jsx:encode(W))).
