%%% eagent_owner_tools_test.erl — what an owner agent got on 2026-11-27:
%%% metrics named by what they measure, trend / compare / correlate, its
%%% own history, a message to its owner, a follow-up, a note in its
%%% documentation, its readings in run_code, and ask_owner errors that say
%%% whom it may ask.
-module(eagent_owner_tools_test).
-include_lib("eunit/include/eunit.hrl").

-define(ID, <<"plant-tt">>).
-define(PLANT, #{<<"id">> => ?ID, <<"name">> => <<"Curing line">>, <<"owner">> => #{<<"name">> => <<"Line engineer">>},
                 <<"depends_on">> => [<<"plant-chiller">>],
                 <<"metrics">> => [#{<<"name">> => <<"tt_101">>, <<"description">> => <<"motor temperature">>,
                                     <<"unit">> => <<"°C"/utf8>>, <<"min">> => 0, <<"max">> => 90},
                                   #{<<"name">> => <<"pt_101">>, <<"description">> => <<"outlet pressure">>,
                                     <<"unit">> => <<"bar">>, <<"min">> => 2, <<"max">> => 6},
                                   #{<<"name">> => <<"ft_101">>, <<"description">> => <<"coolant flow">>,
                                     <<"unit">> => <<"l/min">>},
                                   #{<<"name">> => <<"lt_101">>, <<"description">> => <<"tank level">>,
                                     <<"unit">> => <<"%">>}]}).

owner_tools_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [as_instance(T) || T <- [
        {"a metric named by what it measures", fun by_meaning/0},
        {"trend: the slope, and when the limit is reached", fun trend/0},
        {"compare: this window against an earlier one", fun compare/0},
        {"correlate: two metrics, minute by minute", fun correlate/0},
        {"instance_history: its own events", fun history/0},
        {"notify_owner: on the timeline, at most 3 an hour", fun notify/0},
        {"follow_up: planned, kept, limited", fun follow_up/0},
        {"remember: a note found in its documentation", fun remember/0},
        {"run_code: its readings in DATA", fun run_code_data/0},
        {"ask_owner: an error names whom it may ask", fun ask_owner_whom/0}
     ]] end}.

%% eunit runs each test in its own process: the instance it acts for, there
as_instance({Name, F}) -> {Name, fun() -> put(eagent_agent_id, <<"profile-", ?ID/binary>>), F() end}.

setup() ->
    Dir = filename:join(scratch(), "eagent_owner_tools_test_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_VECTORDB_DIR", "vectordb"},
                                                          {"AGENTS_PROFILES_DIR", "profiles"},
                                                          {"AGENTS_METRICS_DIR", "metrics"},
                                                          {"AGENTS_PROCEDURES_DIR", "procedures"},
                                                          {"AGENTS_STATS_DIR", "stats"}]],
    [ok = filelib:ensure_dir(filename:join([Dir, Sub, "x"])) || Sub <- ["vectordb", "stats"]],
    application:load(vecstore),
    {ok, _} = application:ensure_all_started(vecstore),
    ok = fake_embeddings_server:start(),
    os:putenv("EMBEDDINGS_BASE_URL", fake_embeddings_server:base_url()),
    os:putenv("EMBEDDINGS_MODEL", "test-embed"),
    Pids = [start(M) || M <- [agent_tools, vector_knowledge_store, device_metrics, device_profiles,
                              eagent_stats, eagent_events, eagent_followups]],
    {ok, _} = device_profiles:put_profile(?PLANT),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"plant-chiller">>, <<"name">> => <<"Chiller">>}),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"plant-other">>, <<"name">> => <<"Unrelated">>}),
    put(eagent_agent_id, <<"profile-", ?ID/binary>>),
    #{dir => Dir, pids => Pids}.

cleanup(#{dir := Dir, pids := Pids}) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    %% follow_up/0 restarts eagent_followups: that one is not in Pids
    [catch gen_server:stop(N) || N <- [eagent_followups], whereis(N) =/= undefined],
    fake_embeddings_server:stop(),
    application:stop(vecstore),
    [os:unsetenv(V) || V <- ["AGENTS_VECTORDB_DIR", "AGENTS_PROFILES_DIR", "AGENTS_METRICS_DIR",
                             "AGENTS_PROCEDURES_DIR", "AGENTS_STATS_DIR", "EMBEDDINGS_BASE_URL", "EMBEDDINGS_MODEL"]],
    file:del_dir_r(Dir).

%% -- device_metrics ------------------------------------------------------------------

by_meaning() ->
    %% a quarter of an hour ago: outside the later tests' windows
    record(#{<<"tt_101">> => 61.5, <<"pt_101">> => 4.2, <<"ft_101">> => 30, <<"lt_101">> => 50}, 15 * 60_000),
    {ok, R} = dm(#{<<"operation">> => <<"summary">>, <<"metric">> => <<"temperature">>}),
    ?assertMatch(#{<<"metric">> := <<"tt_101">>, <<"resolved_from">> := <<"temperature">>, <<"last">> := 61.5}, R),
    ?assertMatch({ok, #{<<"metric">> := <<"pt_101">>}}, dm(#{<<"operation">> => <<"summary">>, <<"metric">> => <<"outlet pressure">>})),
    {error, {unknown_metric, <<"vibration">>, #{<<"available_metrics">> := L}}} =
        agent_tools:execute_tool(device_metrics, #{<<"operation">> => <<"summary">>, <<"device">> => ?ID,
                                                   <<"metric">> => <<"vibration">>}),
    ?assert(lists:member(#{<<"metric">> => <<"tt_101">>, <<"measures">> => <<"motor temperature (°C)"/utf8>>}, L)).

trend() ->
    %% 0.5 °C a minute for 10 minutes, ending at 80: the limit (90) in 20 minutes
    [record(#{<<"tt_101">> => 75.0 + 0.5 * M}, (10 - M) * 60_000) || M <- lists:seq(0, 10)],
    {ok, R} = dm(#{<<"operation">> => <<"trend">>, <<"metric">> => <<"tt_101">>, <<"window_minutes">> => 12}),
    ?assertMatch(#{<<"last">> := 80.0, <<"max">> := 90}, R),
    ?assert(abs(maps:get(<<"slope_per_minute">>, R) - 0.5) < 0.01),
    ?assert(abs(maps:get(<<"reaches_max_in_minutes">>, R) - 20.0) < 0.5),
    ?assert(maps:get(<<"fit_r2">>, R) > 0.99).

compare() ->
    [record(#{<<"pt_101">> => 3.0}, 1440 * 60_000 + M * 60_000) || M <- [1, 2, 3]],
    [record(#{<<"pt_101">> => 4.5}, M * 60_000) || M <- [1, 2, 3]],
    {ok, R} = dm(#{<<"operation">> => <<"compare">>, <<"metric">> => <<"pt_101">>, <<"window_minutes">> => 10}),
    ?assertMatch(#{<<"earlier">> := #{<<"mean">> := 3.0}, <<"offset_minutes">> := 1440}, R),
    ?assert(abs(maps:get(<<"mean_change">>, R) - maps:get(<<"mean">>, maps:get(<<"now">>, R)) + 3.0) < 0.001).

correlate() ->
    [record(#{<<"ft_101">> => 20 + M, <<"lt_101">> => 80 - M * 1.5}, (30 - M) * 60_000 + 7) || M <- lists:seq(20, 29)],
    {ok, R} = dm(#{<<"operation">> => <<"correlate">>, <<"metric">> => <<"ft_101">>, <<"metric2">> => <<"tank level">>,
                   <<"window_minutes">> => 12}),
    ?assertMatch(#{<<"reading">> := <<"strongly related">>}, R),
    ?assert(maps:get(<<"pearson_r">>, R) < -0.9),            %% the level falls as the flow rises
    ?assertMatch({error, {too_few_shared_minutes, _}},
                 agent_tools:execute_tool(device_metrics, #{<<"operation">> => <<"correlate">>, <<"device">> => ?ID,
                                                            <<"metric">> => <<"ft_101">>, <<"metric2">> => <<"lt_101">>,
                                                            <<"window_minutes">> => 1})).

%% -- the instance's own tools --------------------------------------------------------

history() ->
    eagent_events:emit(<<"profile.changed">>, ?ID, #{fields => [<<"instructions">>]}),
    timer:sleep(50),
    {ok, R} = agent_tools:execute_tool(instance_history, #{<<"kind">> => <<"events">>}),
    ?assertMatch([#{<<"type">> := <<"profile.changed">>} | _], maps:get(<<"events">>, R)),
    put(eagent_agent_id, undefined),
    ?assertMatch({error, _}, agent_tools:execute_tool(instance_history, #{})),
    put(eagent_agent_id, <<"profile-", ?ID/binary>>).

notify() ->
    Note = #{<<"subject">> => <<"Coolant flow falling">>, <<"message">> => <<"Down 30% since yesterday.">>},
    {ok, R} = agent_tools:execute_tool(notify_owner, Note),
    ?assertMatch(#{<<"notified">> := <<"Line engineer">>, <<"mail">> := <<"the owner has no e-mail address", _/binary>>}, R),
    timer:sleep(50),
    {ok, _} = agent_tools:execute_tool(notify_owner, Note),
    {ok, _} = agent_tools:execute_tool(notify_owner, Note),
    timer:sleep(50),
    ?assertMatch({error, <<"notify_owner: 3 messages", _/binary>>}, agent_tools:execute_tool(notify_owner, Note)),
    ?assertMatch({error, _}, agent_tools:execute_tool(notify_owner, #{<<"subject">> => <<"x">>})).

follow_up() ->
    Q = #{<<"in_minutes">> => 30, <<"question">> => <<"Has the flow recovered?">>},
    {ok, #{<<"follow_up">> := Id, <<"due_in_minutes">> := 30}} = agent_tools:execute_tool(follow_up, Q),
    ?assertMatch([#{id := Id}], eagent_followups:pending(?ID)),
    ?assertMatch({error, _}, agent_tools:execute_tool(follow_up, Q#{<<"in_minutes">> => 2})),
    [{ok, _} = agent_tools:execute_tool(follow_up, Q) || _ <- [1, 2, 3, 4]],
    ?assertMatch({error, <<"follow_up: 5 follow-ups", _/binary>>}, agent_tools:execute_tool(follow_up, Q)),
    %% kept across a restart
    ok = gen_server:stop(eagent_followups),
    _ = start(eagent_followups),
    ?assertEqual(5, length(eagent_followups:pending(?ID))).

remember() ->
    {ok, #{<<"noted">> := DocId}} =
        agent_tools:execute_tool(remember, #{<<"title">> => <<"Flow sensor">>,
                                             <<"note">> => <<"ft_101 reads low when the strainer is clogged; cleaning it fixed the 2026-11 drop.">>}),
    {ok, Hits} = vector_knowledge_store:search(?ID, <<"strainer clogged flow">>, 3),
    ?assert(lists:any(fun({_, Id, _}) -> Id =:= DocId end, Hits)),
    timer:sleep(50),
    ?assertMatch([#{type := <<"note.added">>} | _], eagent_events:timeline(?ID, #{types => [<<"note.added">>]})).

run_code_data() ->
    meck:new(sandbox_manager, [non_strict, no_link]),
    try
        Self = self(),
        meck:expect(sandbox_manager, execute, fun(_, python, Code) -> Self ! {code, Code}, {ok, <<"ok\n">>} end),
        {ok, #{<<"exit_status">> := 0}} =
            eagent_run_code:tool(#{<<"language">> => <<"python">>, <<"code">> => <<"print(len(DATA['pt_101']))">>,
                                   <<"data">> => #{<<"metrics">> => [<<"pt_101">>], <<"window_minutes">> => 60}}),
        receive {code, C} ->
            [_, B64 | _] = binary:split(C, <<"'">>, [global]),
            Data = json:decode(base64:decode(B64)),
            ?assertMatch(#{<<"pt_101">> := [[_, _] | _]}, Data),
            ?assertNotEqual(nomatch, binary:match(C, <<"print(len(DATA['pt_101']))">>))
        after 1000 -> error(no_code)
        end,
        ?assertMatch({error, <<"run_code: no such metrics: rpm", _/binary>>},
                     eagent_run_code:tool(#{<<"language">> => <<"python">>, <<"code">> => <<"1">>,
                                            <<"data">> => #{<<"metrics">> => [<<"rpm">>]}})),
        ?assertMatch({error, _}, eagent_run_code:tool(#{<<"language">> => <<"lua">>, <<"code">> => <<"1">>,
                                                        <<"data">> => #{}}))
    after
        meck:unload(sandbox_manager)
    end.

ask_owner_whom() ->
    {error, Msg} = eagent_owners:tool(#{<<"owner">> => <<"plant-other">>, <<"question">> => <<"Status?">>}),
    ?assertNotEqual(nomatch, binary:match(Msg, <<"You can ask: plant-chiller (Chiller)">>)).

%% -- helpers ------------------------------------------------------------------------

dm(Args) -> case agent_tools:execute_tool(device_metrics, Args#{<<"device">> => ?ID}) of
                {ok, J} -> {ok, json:decode(J)};
                E -> E
            end.

record(Metrics, AgoMs) ->
    {ok, _} = device_metrics:record(?ID, Metrics, erlang:system_time(millisecond) - AgoMs).

start(M) ->
    case whereis(M) of
        undefined -> ok;
        Old -> catch gen_server:stop(Old)
    end,
    {ok, Pid} = case M of
        agent_tools -> agent_tools:start_link(#{});
        _ -> M:start_link()
    end,
    unlink(Pid),
    Pid.

scratch() ->
    {ok, Cwd} = file:get_cwd(),
    filename:join(Cwd, "_build/test").
