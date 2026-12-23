%%% eagent_pipeline_more_test.erl — the cognitive pipeline's improvements of
%%% 2026-11-27: every read checked against the ranges, a spike handed over
%%% once, the model's own sentence for fast answers, paraphrases without an
%%% embedder, a re-read instead of an answer from memory, read-only answers
%%% judged by themselves, and STEM's tracker kept across a restart.
-module(eagent_pipeline_more_test).
-include_lib("eunit/include/eunit.hrl").

-define(ID, <<"pump-more">>).
-define(PUMP, #{<<"id">> => ?ID, <<"name">> => <<"Pump">>,
                <<"metrics">> => [#{<<"name">> => <<"pressure_bar">>, <<"unit">> => <<"bar">>, <<"min">> => 2, <<"max">> => 6},
                                  #{<<"name">> => <<"temp_c">>, <<"unit">> => <<"°C"/utf8>>, <<"min">> => 0, <<"max">> => 80}]}).
-define(SUMMARY(Last, Min, Max), #{<<"metric">> => <<"pressure_bar">>, <<"last">> => Last, <<"min">> => Min,
                                   <<"max">> => Max, <<"mean">> => Last, <<"count">> => 3, <<"window_ms">> => 600000}).

more_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [
        {"a list of all metrics is checked against every range", fun list_metrics_checked/0},
        {"recent samples and other reads are checked too", fun other_reads_checked/0},
        {"a spike that is over goes to the model once, then is reported", fun excursion_once/0},
        {"a reply becomes a template only when every number is clear", fun templates/0},
        {"a fast answer in the model's own words, with today's value", fun natural_fast_answer/0},
        {"without an embedder, paraphrases match by their words", fun lexical_match/0},
        {"an answer from memory is asked again, reading first", fun reread/0},
        {"a read-only answer is judged by what it read and stated", fun answer_outcomes/0},
        {"STEM's tracker keeps its status across a restart", fun tracker_persists/0}
     ] end}.

setup() ->
    Dir = filename:join(scratch(), "eagent_more_test_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_VECTORDB_DIR", "vectordb"},
                                                          {"AGENTS_PROFILES_DIR", "profiles"},
                                                          {"AGENTS_METRICS_DIR", "metrics"},
                                                          {"AGENTS_PROCEDURES_DIR", "procedures"},
                                                          {"AGENTS_STATS_DIR", "stats"}]],
    ok = filelib:ensure_dir(filename:join([Dir, "vectordb", "x"])),
    ok = filelib:ensure_dir(filename:join([Dir, "stats", "x"])),
    application:load(vecstore),
    {ok, _} = application:ensure_all_started(vecstore),
    ok = fake_embeddings_server:start(),
    os:putenv("EMBEDDINGS_BASE_URL", fake_embeddings_server:base_url()),
    os:putenv("EMBEDDINGS_MODEL", "test-embed"),
    Pids = [start(M) || M <- [agent_tools, vector_knowledge_store, procedure_store, device_metrics,
                              device_profiles, eagent_stats, stem_status_tracker]],
    {ok, _} = device_profiles:put_profile(?PUMP),
    {ok, _} = device_metrics:record(?ID, #{<<"pressure_bar">> => 4.2, <<"temp_c">> => 40}, undefined),
    #{dir => Dir, pids => Pids}.

cleanup(#{dir := Dir, pids := Pids}) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    catch gen_server:stop(stem_status_tracker),
    fake_embeddings_server:stop(),
    application:stop(vecstore),
    [os:unsetenv(V) || V <- ["AGENTS_VECTORDB_DIR", "AGENTS_PROFILES_DIR", "AGENTS_METRICS_DIR",
                             "AGENTS_PROCEDURES_DIR", "AGENTS_STATS_DIR", "EMBEDDINGS_BASE_URL", "EMBEDDINGS_MODEL"]],
    file:del_dir_r(Dir).

%% -- 1: every read checked ---------------------------------------------------------

list_metrics_checked() ->
    Proc = proc([#{<<"tool">> => <<"device_metrics">>,
                   <<"args">> => #{<<"operation">> => <<"list_metrics">>, <<"device">> => ?ID}}]),
    ?assertMatch({ok, _, _}, fast_path:replay(Proc, ?PUMP)),
    {ok, _} = device_metrics:record(?ID, #{<<"temp_c">> => 91}, undefined),
    ?assertMatch({escalate, {abnormal, #{metric := <<"temp_c">>, value := 91}}, _}, fast_path:replay(Proc, ?PUMP)),
    {ok, _} = device_metrics:record(?ID, #{<<"temp_c">> => 40}, undefined).

other_reads_checked() ->
    Names = [<<"pressure_bar">>, <<"temp_c">>],
    %% recent samples: the last is now, the others are the window
    ?assertEqual([{<<"pressure_bar">>, 4.0, [7.1, 4.0]}],
                 fast_path:observations(<<"device_metrics">>, #{<<"metric">> => <<"pressure_bar">>},
                                        #{<<"metric">> => <<"pressure_bar">>,
                                          <<"samples">> => [#{<<"value">> => 7.1}, #{<<"value">> => 4.0}]}, Names)),
    %% a device API's JSON, or an MCP tool's: numbers under a metric's name, at any depth
    ?assertEqual([{<<"temp_c">>, 85, []}],
                 fast_path:observations(<<"device_api">>, #{}, #{<<"status">> => #{<<"temp_c">> => 85, <<"id">> => 7}}, Names)).

%% -- 4: a spike, once -------------------------------------------------------------

excursion_once() ->
    Proc = proc([#{<<"tool">> => <<"device_metrics">>,
                   <<"args">> => #{<<"operation">> => <<"summary">>, <<"device">> => ?ID, <<"metric">> => <<"pressure_bar">>}}]),
    {ok, _} = device_metrics:record(?ID, #{<<"pressure_bar">> => 7.4}, undefined),
    timer:sleep(5),
    {ok, _} = device_metrics:record(?ID, #{<<"pressure_bar">> => 4.3}, undefined),
    ?assertMatch({escalate, {abnormal, #{value := 7.4, now := 4.3}}, _}, fast_path:replay(Proc, ?PUMP)),
    %% handed over once: from then on the routine answer reports it
    {ok, Reply, _} = fast_path:replay(Proc, ?PUMP),
    ?assertNotEqual(nomatch, binary:match(Reply, <<"pressure_bar peaked at 7.4 bar in this window">>)),
    ?assertNotEqual(nomatch, binary:match(Reply, <<"it is 4.3 bar now">>)),
    %% a value out of range now always goes to the model
    {ok, _} = device_metrics:record(?ID, #{<<"pressure_bar">> => 7.0}, undefined),
    ?assertMatch({escalate, {abnormal, #{value := 7.0}}, _}, fast_path:replay(Proc, ?PUMP)),
    {ok, _} = device_metrics:record(?ID, #{<<"pressure_bar">> => 4.2}, undefined).

%% -- 6: the model's sentence --------------------------------------------------------

templates() ->
    Step = fun(R) -> [{<<"device_metrics">>, #{<<"metric">> => <<"pressure_bar">>, <<"window_minutes">> => 10}, R}] end,
    T = fast_path:reply_template(<<"The outlet pressure is 4.2 bar.">>, Step(?SUMMARY(4.2, 4.1, 4.3)),
                                 <<"What is the outlet pressure now?">>, ?PUMP),
    ?assertMatch([<<"The outlet pressure is ">>, #{<<"path">> := [<<"last">>], <<"decimals">> := 1}, <<" bar.">>], T),
    ?assertEqual({ok, <<"The outlet pressure is 5.1 bar.">>}, fast_path:fill_template(T, [?SUMMARY(5.06, 4.9, 5.2)])),
    %% the range's limits and the window's minutes stay as written; "max" names the field
    T2 = fast_path:reply_template(<<"It is 4.2 bar (normal 2 to 6), max 4.3 over 10 minutes.">>,
                                  Step(?SUMMARY(4.2, 4.1, 4.3)), <<"pressure now?">>, ?PUMP),
    ?assertEqual({ok, <<"It is 5.0 bar (normal 2 to 6), max 5.5 over 10 minutes.">>},
                 fast_path:fill_template(T2, [?SUMMARY(5.0, 4.8, 5.5)])),
    %% learned from one sample: replayed with more, it states the newest, not
    %% the one it read then (the learning live test, B2, said 55 % for 61 %)
    Recent = fun(Vs) -> #{<<"metric">> => <<"pressure_bar">>,
                          <<"samples">> => [#{<<"ts">> => I, <<"value">> => V} || {I, V} <- lists:enumerate(Vs)]} end,
    StepR = [{<<"device_metrics">>, #{<<"metric">> => <<"pressure_bar">>, <<"operation">> => <<"recent">>}, Recent([4.2])}],
    T3 = fast_path:reply_template(<<"The pressure is 4.2 bar.">>, StepR, <<"pressure now?">>, ?PUMP),
    ?assertEqual({ok, <<"The pressure is 5.1 bar.">>}, fast_path:fill_template(T3, [Recent([4.2, 4.6, 5.1])])),
    %% one sample in a summary: last, min, max and mean are equal; the value now wins
    T4 = fast_path:reply_template(<<"The pressure is 4.2 bar.">>, Step(?SUMMARY(4.2, 4.2, 4.2)), <<"pressure now?">>, ?PUMP),
    ?assertEqual({ok, <<"The pressure is 5.1 bar.">>}, fast_path:fill_template(T4, [?SUMMARY(5.1, 4.2, 5.1)])),
    %% a number from nowhere, one that could be a limit or a reading, or a learned abnormal value: no template
    ?assertEqual(null, fast_path:reply_template(<<"It is 4.2 bar, checked 3 hours ago.">>, Step(?SUMMARY(4.2, 4.1, 4.3)), <<"p?">>, ?PUMP)),
    ?assertEqual(null, fast_path:reply_template(<<"It is 6 bar.">>, Step(?SUMMARY(6, 5.9, 6)), <<"p?">>, ?PUMP)),
    ?assertEqual(null, fast_path:reply_template(<<"It is 7.4 bar.">>, Step(?SUMMARY(7.4, 7.1, 7.5)), <<"p?">>, ?PUMP)),
    %% a missing field when filling: the routine answer instead
    ?assertEqual(none, fast_path:fill_template(T, [#{<<"metric">> => <<"pressure_bar">>}])).

natural_fast_answer() ->
    %% an instance of its own: no spike in its window (a reply learned during one gets no template)
    Id0 = <<"pump-calm">>,
    {ok, _} = device_profiles:put_profile(maps:put(<<"id">>, Id0, ?PUMP)),
    {ok, _} = device_metrics:record(Id0, #{<<"pressure_bar">> => 4.2}, undefined),
    Ask = <<"How high is the outlet pressure at the moment?">>,
    {ok, R1} = eagent_pipeline:run(Id0, Ask, #{deep => fun(M) -> value_model(M, Id0) end}),
    ?assertMatch(#{path := deep, learned := #{learned := _}}, R1),
    [#{<<"id">> := Id, <<"reply_template">> := T}] = [P || #{<<"example">> := E} = P <- procedure_store:list(Id0), E =:= Ask],
    ?assert(is_list(T)),
    {ok, _} = fast_path:set_status(Id, <<"committed">>),
    {ok, _} = device_metrics:record(Id0, #{<<"pressure_bar">> => 5.5}, undefined),
    {ok, R2} = eagent_pipeline:run(Id0, Ask, #{deep => fun(_) -> error(no_model) end}),
    ?assertMatch(#{path := fast}, R2),
    ?assertEqual(<<"The outlet pressure is 5.5 bar.">>, maps:get(reply, R2)),
    %% an answer learned during a spike (no template) keeps the template it had
    {ok, _} = device_metrics:record(Id0, #{<<"pressure_bar">> => 7.2}, undefined),
    {ok, _} = device_metrics:record(Id0, #{<<"pressure_bar">> => 4.4}, undefined),
    {ok, R3} = eagent_pipeline:run(Id0, Ask, #{deep => fun(M) -> value_model(M, Id0) end}),
    ?assertMatch(#{path := deep, learned := #{merged := Id}}, R3),
    {ok, R4} = eagent_pipeline:run(Id0, Ask, #{deep => fun(_) -> error(no_model) end}),
    ?assertMatch(#{path := fast}, R4),
    ?assertNotEqual(nomatch, binary:match(maps:get(reply, R4), <<"The outlet pressure is 4.4 bar. pressure_bar peaked at 7.2 bar">>)).

%% -- 7: words, without an embedder --------------------------------------------------

lexical_match() ->
    ?assert(fast_path:lexical_score(<<"what is the outlet pressure now">>, <<"outlet pressure now please">>) >= 0.6),
    ?assert(fast_path:lexical_score(<<"what is the outlet pressure now">>, <<"why did the pump stop">>) < 0.3),
    Taught = <<"What is the outlet pressure now?">>,
    {ok, _} = eagent_pipeline:run(?ID, Taught, #{deep => fun value_model/1, mode => deep}),
    os:unsetenv("EMBEDDINGS_BASE_URL"), os:unsetenv("EMBEDDINGS_MODEL"), os:unsetenv("VLLM_BASE_URL"),
    try
        Cands = fast_path:candidates(?ID, <<"Outlet pressure now, please?">>, 0.92),
        ?assert(lists:any(fun({_, #{<<"example">> := E}}) -> E =:= Taught end, Cands)),
        %% another question shares too few words
        ?assertEqual([], [C || {_, #{<<"example">> := E}} = C <- fast_path:candidates(?ID, <<"Why did the pump stop?">>, 0.92),
                               E =:= Taught])
    after
        os:putenv("EMBEDDINGS_BASE_URL", fake_embeddings_server:base_url()),
        os:putenv("EMBEDDINGS_MODEL", "test-embed")
    end.

%% -- 3: no answers from memory ------------------------------------------------------

reread() ->
    Self = self(),
    Deep = fun(Msg) ->
               Self ! {asked, Msg},
               case binary:match(Msg, <<"you read none in this request">>) of
                   nomatch -> {ok, <<"The pressure is 7.6 bar.">>, [], undefined};     %% from memory, no tool
                   _ -> value_model(Msg)
               end
           end,
    {ok, R} = eagent_pipeline:run(?ID, <<"And the pressure, what is it now?">>, #{deep => Deep, mode => deep}),
    ?assertEqual(<<"The outlet pressure is 4.2 bar.">>, maps:get(reply, R)),
    [Reason] = [D || #{phase := reason, data := D} <- maps:get(phase_trace, R)],
    ?assertMatch(#{reread := _}, Reason),
    ?assertEqual(2, length(flush(asked))).

%% -- 2: read-only answers judged by themselves --------------------------------------

answer_outcomes() ->
    Read = [#{tool => <<"device_metrics">>, args => #{}, result => {ok, <<"{}">>}}],
    Docs = [#{tool => <<"knowledge_base_retrieval">>, args => #{},
              result => {ok, <<"[{\"source\":\"X200 manual\",\"text\":\"...\"}]">>}}],
    St = fun(O) -> element(2, O) end,
    ?assertEqual(success, St(learn_profile_runner:answer_outcome(<<"The pressure is 4.2 bar.">>, Read, ?PUMP))),
    ?assertEqual(failure, St(learn_profile_runner:answer_outcome(<<"The pressure is 4.2 bar.">>, Docs, ?PUMP))),
    ?assertEqual(success, St(learn_profile_runner:answer_outcome(<<"Per the X200 manual, check the valve.">>, Docs, ?PUMP))),
    ?assertEqual(none, learn_profile_runner:answer_outcome(<<"Hello.">>, [], ?PUMP)).

%% -- the tracker across a restart ---------------------------------------------------

tracker_persists() ->
    {ok, _} = eagent_pipeline:run(?ID, <<"Status of the pump please">>, #{deep => fun value_model/1, mode => deep}),
    timer:sleep(100),
    {ok, Before} = stem_status_tracker:get_status(<<"profile-pump-more">>),
    ok = gen_server:stop(stem_status_tracker),
    _ = start(stem_status_tracker),
    {ok, After} = stem_status_tracker:get_status(<<"profile-pump-more">>),
    ?assertEqual(maps:get(total_tasks, Before), maps:get(total_tasks, After)),
    ?assert(length(stem_status_tracker:get_history(<<"profile-pump-more">>, 10)) >= 1).

%% -- helpers ------------------------------------------------------------------------

proc(Steps) ->
    #{<<"id">> => <<"p-", (integer_to_binary(erlang:unique_integer([positive])))/binary>>, <<"kind">> => <<"steps">>,
      <<"steps">> => Steps, <<"status">> => <<"committed">>}.

%% A model that reads the pressure and states it, as the live one does.
value_model(Msg) -> value_model(Msg, ?ID).

value_model(_Msg, Dev) ->
    Args = #{<<"operation">> => <<"summary">>, <<"device">> => Dev, <<"metric">> => <<"pressure_bar">>},
    {ok, Raw} = Result = agent_tools:execute_tool(device_metrics, Args),
    #{<<"last">> := L} = jsx:decode(Raw, [return_maps]),
    {ok, iolist_to_binary(["The outlet pressure is ", float_to_binary(float(L), [{decimals, 1}]), " bar."]),
     [#{tool => <<"device_metrics">>, args => Args, result => Result}], undefined}.

flush(Tag) ->
    receive {Tag, X} -> [X | flush(Tag)] after 0 -> [] end.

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
