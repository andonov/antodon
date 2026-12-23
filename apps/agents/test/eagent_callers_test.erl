%%% eagent_callers_test.erl — the Caller Profiler: the signals a request's
%%% words give, the moving average and the confidence, the ten behaviour
%%% parameters (the paper's defaults for someone new), what the model is told,
%%% who is never profiled, and forgetting a caller.
-module(eagent_callers_test).
-include_lib("eunit/include/eunit.hrl").

signals_test() ->
    S = fun(M) -> eagent_callers:signals(M) end,
    ?assertMatch(#{verbosity := +0.0}, S(<<"Briefly: is the pump on?">>)),
    ?assertMatch(#{verbosity := 1.0}, S(<<"Explain fully and in detail why it trips.">>)),
    ?assertMatch(#{correctness := 1.0, evidence := 1.0}, S(<<"Give the exact value, based on the manual.">>)),
    ?assertMatch(#{structure := 1.0}, S(<<"List the steps as a list.">>)),
    ?assertMatch(#{urgency := 1.0}, S(<<"Urgent: the alarm is on right now.">>)),
    ?assertEqual(#{}, S(<<"ok">>)).

caller_test() ->
    C = fun(O) -> eagent_callers:caller(O) end,
    ?assertEqual(<<"anna">>, C(#{requester => <<"anna">>})),
    ?assertEqual(<<"operator">>, C(#{})),
    [?assertEqual(undefined, C(#{requester => R})) || R <- [<<"public">>, <<"owner:pump">>, <<"monitor">>, <<"golden">>]],
    ?assertEqual(undefined, C(#{mode => monitor})).

profiler_test_() ->
    {setup,
     fun() ->
         Dir = filename:join(element(2, file:get_cwd()), "_build/test/callers_" ++ integer_to_list(erlang:unique_integer([positive]))),
         ok = filelib:ensure_dir(filename:join(Dir, "x")),
         os:putenv("AGENTS_STATS_DIR", Dir),
         {ok, P} = eagent_callers:start_link(), unlink(P), Dir
     end,
     fun(Dir) -> gen_server:stop(eagent_callers), os:unsetenv("AGENTS_STATS_DIR"), file:del_dir_r(Dir) end,
     [{"someone new gets the paper's defaults, and nothing in the prompt", fun newcomer/0},
      {"the moving average and the confidence", fun ema/0},
      {"a terse, precise caller: brief answers, more checking", fun terse_precise/0},
      {"a caller writing Bulgarian gets answers in Bulgarian", fun bulgarian/0},
      {"a caller can be forgotten", fun forget/0}]}.

newcomer() ->
    P = eagent_callers:params(<<"nobody-yet">>, #{complexity => medium}),
    D = eagent_callers:defaults(),
    [?assertEqual(maps:get(K, D), maps:get(K, P)) || K <- maps:keys(D)],
    ?assertEqual(0.0, maps:get(confidence, P)),
    ?assertEqual(<<>>, eagent_callers:instruction(P)),
    %% a complex request still reasons deeper and plans longer
    C = eagent_callers:params(<<"nobody-yet">>, #{complexity => complex}),
    ?assertEqual(4, maps:get(reasoning_depth, C)),
    ?assertEqual(14, maps:get(max_plan_steps, C)).

ema() ->
    eagent_callers:observe(<<"ema">>, <<"Briefly: pressure?">>, #{}),
    sync(),
    {ok, #{style := #{verbosity := V1}, interactions := 1, confidence := C1}} = eagent_callers:profile(<<"ema">>),
    ?assertEqual(0.45, V1),                       %% 0.9 * 0.5 + 0.1 * 0.0
    ?assertEqual(0.09, C1),                       %% 1 / (1 + 10)
    eagent_callers:observe(<<"ema">>, <<"Briefly: flow?">>, #{}),
    sync(),
    {ok, #{style := #{verbosity := V2}, interactions := 2}} = eagent_callers:profile(<<"ema">>),
    ?assertEqual(0.405, V2).

terse_precise() ->
    [eagent_callers:observe(<<"terse">>, <<"Briefly, the exact value, based on the manual, please verify it.">>, #{})
     || _ <- lists:seq(1, 30)],
    sync(),
    P = eagent_callers:params(<<"terse">>, #{complexity => medium}),
    ?assert(maps:get(confidence, P) > 0.7),
    ?assert(maps:get(verbosity, P) < 0.3),
    ?assert(maps:get(tool_use_preference, P) > 0.65),
    ?assert(maps:get(confidence_threshold, P) > 0.75),
    I = eagent_callers:instruction(P),
    ?assertNotEqual(nomatch, binary:match(I, <<"briefly">>)),
    ?assertNotEqual(nomatch, binary:match(I, <<"Check facts with your tools">>)).

bulgarian() ->
    [eagent_callers:observe(<<"ivan">>, <<"Какво е налягането сега?"/utf8>>, #{}) || _ <- lists:seq(1, 5)],
    sync(),
    P = eagent_callers:params(<<"ivan">>, #{}),
    ?assertEqual(<<"bg">>, maps:get(language, P)),
    ?assertNotEqual(nomatch, binary:match(eagent_callers:instruction(P), <<"Bulgarian">>)),
    {ok, #{style := #{language := <<"bg">>}}} = eagent_callers:profile(<<"ivan">>).

forget() ->
    eagent_callers:observe(<<"gone">>, <<"hello">>, #{}),
    sync(),
    {ok, _} = eagent_callers:profile(<<"gone">>),
    ok = eagent_callers:forget(<<"gone">>),
    ?assertEqual({error, not_found}, eagent_callers:profile(<<"gone">>)),
    ?assertNot(lists:member(<<"gone">>, [maps:get(caller, C) || C <- eagent_callers:list()])).

%% observe is a cast: a call after it has been handled
sync() -> sys:get_state(eagent_callers), ok.
