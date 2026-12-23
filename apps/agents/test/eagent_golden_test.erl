%%% eagent_golden_test.erl — golden sets: checks on answers, runs through
%%% the pipeline, regressions raise an alert, corrections become cases.
-module(eagent_golden_test).
-include_lib("eunit/include/eunit.hrl").

-define(I, <<"tu-pump">>).

%% -- pure ---------------------------------------------------------------------

checks_test() ->
    Ctx = #{reply => <<"The pressure is 4.2 bar, within 0 to 6 bar.">>, tools => [<<"device_metrics">>]},
    Env = #{metric_value => fun(<<"pressure_bar">>) -> 4.21; (_) -> undefined end,
            judge => fun(_, <<"good">>) -> true; (_, <<"bad">>) -> false; (_, _) -> {error, busy} end},
    C = fun(Check) -> element(1, eagent_golden:check(Check, Ctx, Env)) end,
    ?assert(C(#{<<"type">> => <<"contains">>, <<"text">> => <<"WITHIN 0 TO 6">>})),
    ?assertNot(C(#{<<"type">> => <<"not_contains">>, <<"text">> => <<"bar">>})),
    ?assert(C(#{<<"type">> => <<"uses_tool">>, <<"tool">> => <<"device_metrics">>})),
    ?assertNot(C(#{<<"type">> => <<"uses_tool">>, <<"tool">> => <<"knowledge_base_retrieval">>})),
    ?assert(C(#{<<"type">> => <<"metric">>, <<"metric">> => <<"pressure_bar">>})),
    {true, Detail} = eagent_golden:check(#{<<"type">> => <<"metric">>, <<"metric">> => <<"pressure_bar">>}, Ctx, Env),
    ?assertEqual(<<"states pressure_bar = 4.21 (±5%)"/utf8>>, Detail),
    %% a value read during the run counts, though the metric moved since
    Moving = Env#{metric_value => fun(<<"pressure_bar">>) -> [3.0, 4.2, 5.5] end},
    {true, D2} = eagent_golden:check(#{<<"type">> => <<"metric">>, <<"metric">> => <<"pressure_bar">>}, Ctx, Moving),
    ?assertEqual(<<"states pressure_bar = 3.0–5.5 (±5%)"/utf8>>, D2),
    ?assertNot(C(#{<<"type">> => <<"metric">>, <<"metric">> => <<"pressure_bar">>, <<"tolerance_pct">> => 0})),
    ?assertNot(C(#{<<"type">> => <<"metric">>, <<"metric">> => <<"flow">>})),
    ?assert(C(#{<<"type">> => <<"reference">>, <<"answer">> => <<"good">>})),
    ?assertNot(C(#{<<"type">> => <<"reference">>, <<"answer">> => <<"bad">>})),
    ?assertNot(C(#{<<"type">> => <<"reference">>, <<"answer">> => <<"other">>})).

validate_test() ->
    {ok, #{<<"id">> := <<"case_", _/binary>>, <<"source">> := <<"manual">>}} =
        eagent_golden:validate(#{<<"question">> => <<"q?">>, <<"checks">> => [#{<<"type">> => <<"contains">>, <<"text">> => <<"x">>}]}),
    ?assertMatch({error, {invalid, <<"checks">>, _}}, eagent_golden:validate(#{<<"question">> => <<"q?">>, <<"checks">> => []})),
    ?assertMatch({error, {invalid, <<"checks">>, _}},
                 eagent_golden:validate(#{<<"question">> => <<"q?">>, <<"checks">> => [#{<<"type">> => <<"vibes">>}]})),
    ?assertMatch({error, {invalid, <<"question">>, _}}, eagent_golden:validate(#{<<"checks">> => []})).

regressions_test() ->
    Prev = #{cases => [#{id => a, passed => true}, #{id => b, passed => false}, #{id => c, passed => true}]},
    Now = #{cases => [#{id => a, passed => false}, #{id => b, passed => false}, #{id => c, passed => true},
                      #{id => d, passed => false}]},
    ?assertEqual([a], eagent_golden:regressions(Prev, Now)),
    ?assertEqual([], eagent_golden:regressions(null, Now)).

%% -- runs ---------------------------------------------------------------------

run_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     [{timeout, 20, fun run_and_regress/0}, fun correction_becomes_case/0,
      fun helpful_answer_suggested/0]}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/golden_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    os:putenv("AGENTS_GOLDEN_DIR", Dir),
    Mods = [eagent_pipeline, eagent_chat, eagent_monitor, device_metrics, eagent_stats],
    [meck:new(M, [passthrough, non_strict, no_link]) || M <- Mods],
    ets:new(golden_test, [named_table, public]),
    ets:insert(golden_test, {reply, <<"It is 4.2 bar.">>}),
    meck:expect(eagent_pipeline, run, fun(_, _Q, #{requester := <<"golden">>}) ->
        [{reply, R}] = ets:lookup(golden_test, reply),
        {ok, #{reply => R, path => deep, phase_trace => [#{phase => plan, data => #{steps => [<<"device_metrics">>]}}]}}
    end),
    meck:expect(eagent_chat, ask_agent, fun(_, _, none) -> {ok, <<"PASS">>, [], undefined} end),
    meck:expect(eagent_monitor, raise, fun(I, K, F) -> ets:insert(golden_test, {raised, {I, K, F}}), {ok, #{}} end),
    meck:expect(eagent_monitor, clear, fun(I, K) -> ets:insert(golden_test, {cleared, {I, K}}), ok end),
    meck:expect(device_metrics, list_metrics, fun(_) -> [#{metric => <<"pressure_bar">>, last_value => 4.2}] end),
    {ok, Pid} = eagent_golden:start_link(), unlink(Pid),
    {Dir, Pid}.

cleanup({Dir, Pid}) ->
    gen_server:stop(Pid),
    meck:unload(),
    ets:delete(golden_test),
    os:unsetenv("AGENTS_GOLDEN_DIR"),
    file:del_dir_r(Dir).

run_and_regress() ->
    ?assertEqual({error, no_cases}, eagent_golden:run(?I, <<"manual">>)),
    {ok, _} = eagent_golden:put_case(?I, #{<<"id">> => <<"p">>, <<"question">> => <<"Pressure now?">>,
                                           <<"checks">> => [#{<<"type">> => <<"metric">>, <<"metric">> => <<"pressure_bar">>},
                                                            #{<<"type">> => <<"uses_tool">>, <<"tool">> => <<"device_metrics">>}]}),
    #{status := <<"done">>, passed := 1, total := 1, regressions := []} = run_and_wait(),
    ?assertEqual([{cleared, {?I, <<"golden">>}}], ets:lookup(golden_test, cleared)),
    %% the answer gets worse: the case regresses and the owner gets an alert
    ets:insert(golden_test, {reply, <<"No idea.">>}),
    #{passed := 0, regressions := [<<"p">>], previous := #{passed := 1}} = run_and_wait(),
    [{raised, {?I, <<"golden">>, #{kind := golden, detail := Detail}}}] = ets:lookup(golden_test, raised),
    ?assertNotEqual(nomatch, binary:match(Detail, <<"p">>)).

correction_becomes_case() ->
    meck:expect(eagent_stats, recent_runs, fun(_) ->
        [#{run_id => <<"r1">>, instance => ?I, message => <<"Why is the pressure high?">>}] end),
    {ok, #{<<"question">> := <<"Why is the pressure high?">>, <<"source">> := <<"feedback">>,
           <<"checks">> := [#{<<"type">> := <<"reference">>, <<"answer">> := <<"The valve is closed.">>}]}} =
        eagent_golden:from_feedback(?I, <<"r1">>, <<"The valve is closed.">>),
    ?assertEqual({error, unknown_run}, eagent_golden:from_feedback(?I, <<"r2">>, <<"x">>)),
    ?assertEqual(2, length(eagent_golden:cases(?I))),
    ok = eagent_golden:forget(?I),
    ?assertEqual([], eagent_golden:cases(?I)).

%% a helpful answer is only suggested: not run, until the owner saves it
helpful_answer_suggested() ->
    Long = binary:copy(<<"x">>, 400),
    meck:expect(eagent_stats, recent_runs, fun(_) ->
        [#{run_id => <<"h1">>, instance => ?I, message => <<"Is the pump OK?">>, reply => <<"Yes, all within range.">>},
         #{run_id => <<"h2">>, instance => ?I, message => <<"Pump OK?">>, reply => <<Long/binary, "…"/utf8>>},
         #{run_id => <<"h3">>, instance => ?I, message => <<"  is the PUMP ok?">>, reply => <<"Yes.">>}] end),
    {ok, #{<<"id">> := Id, <<"status">> := <<"suggested">>, <<"source">> := <<"helpful">>,
           <<"checks">> := [#{<<"type">> := <<"reference">>, <<"answer">> := <<"Yes, all within range.">>}]}} =
        eagent_golden:suggest_from_helpful(?I, <<"h1">>),
    ?assertEqual({error, answer_not_kept_in_full}, eagent_golden:suggest_from_helpful(?I, <<"h2">>)),
    ?assertEqual({error, already_a_case}, eagent_golden:suggest_from_helpful(?I, <<"h3">>)),
    ?assertEqual({error, unknown_run}, eagent_golden:suggest_from_helpful(?I, <<"nope">>)),
    ?assertEqual([], eagent_golden:cases(?I)),
    ?assertMatch([#{<<"id">> := Id}], eagent_golden:suggestions(?I)),
    ?assertEqual({error, no_cases}, eagent_golden:run(?I, <<"manual">>)),
    %% the owner accepts it (saves the case as it is, or edited)
    [S] = eagent_golden:suggestions(?I),
    {ok, Saved} = eagent_golden:put_case(?I, S),
    ?assertNot(maps:is_key(<<"status">>, Saved)),
    ?assertEqual([], eagent_golden:suggestions(?I)),
    ?assertEqual(1, length(eagent_golden:cases(?I))),
    ?assertEqual(3, eagent_golden:min_cases()),
    ok = eagent_golden:forget(?I).

run_and_wait() ->
    {ok, #{id := Id}} = eagent_golden:run(?I, <<"manual">>),
    wait(Id, 100).

wait(Id, 0) -> error({run_did_not_finish, Id});
wait(Id, N) ->
    case eagent_golden:last_run(?I) of
        #{id := Id, status := <<"done">>} = R -> R;
        _ -> timer:sleep(50), wait(Id, N - 1)
    end.

%% the nightly run: the next HH:MM (UTC), today or tomorrow
ms_until_test() ->
    ?assertEqual(30 * 60_000, eagent_golden:ms_until({3, 30}, {{2026, 10, 25}, {3, 0, 0}})),
    ?assertEqual(86_400_000, eagent_golden:ms_until({3, 30}, {{2026, 10, 25}, {3, 30, 0}})),
    ?assertEqual((23 * 60 + 30) * 60_000, eagent_golden:ms_until({3, 30}, {{2026, 12, 31}, {4, 0, 0}})).
