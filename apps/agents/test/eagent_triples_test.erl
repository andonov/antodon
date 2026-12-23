%%% eagent_triples_test.erl — knowledge triples: the model's reply parsed
%%% (bad ones refused), facts kept once per domain, found for a question by
%%% what it names (tags however written), removed with their source or
%%% domain, extracted from a document in the background (the model mocked),
%%% and which instances keep them.
-module(eagent_triples_test).
-include_lib("eunit/include/eunit.hrl").

parse_test() ->
    ?assertEqual([{<<"Pump P-301">>, <<"has seal kit">>, <<"SK-7731">>}],
                 eagent_triples:parse(<<"{\"triples\": [[\"Pump  P-301\", \"has seal kit\", \"SK-7731\"]]}">>)),
    %% not three texts, empty, or too long: left out
    ?assertEqual([], eagent_triples:parse(<<"{\"triples\": [[\"a\", \"b\"], [\"\", \"p\", \"o\"], [1, 2, 3]]}">>)),
    ?assertEqual([], eagent_triples:parse(<<"{\"triples\": [[\"s\", \"p\", \"", (binary:copy(<<"x">>, 200))/binary, "\"]]}">>)),
    ?assertEqual([], eagent_triples:parse(<<"no json here">>)),
    %% at most 15 a passage
    Many = iolist_to_binary(["{\"triples\": [", lists:join(",", [io_lib:format("[\"s~b\", \"p\", \"o\"]", [I]) || I <- lists:seq(1, 30)]), "]}"]),
    ?assertEqual(15, length(eagent_triples:parse(Many))).

store_test_() ->
    {setup,
     fun() ->
         Dir = filename:join(element(2, file:get_cwd()), "_build/test/triples_" ++ integer_to_list(os:system_time(microsecond))),
         ok = filelib:ensure_dir(filename:join(Dir, "x")),
         os:putenv("AGENTS_STATS_DIR", Dir),
         {ok, P} = eagent_triples:start_link(), unlink(P),
         meck:new(learn_llm, [passthrough, no_link]),
         meck:new(learn_llm_cfg, [passthrough, no_link]),
         meck:expect(learn_llm_cfg, model, fun() -> <<"m">> end),
         Dir
     end,
     fun(Dir) -> gen_server:stop(eagent_triples), meck:unload(), os:unsetenv("AGENTS_STATS_DIR"), file:del_dir_r(Dir) end,
     [{"facts are kept once, and found by what a question names", fun facts/0},
      {"removed with their source, or their domain", fun removal/0},
      {"a document is extracted in the background, each fact with its source", fun extraction/0}]}.

facts() ->
    {ok, Id} = eagent_triples:add(<<"pump">>, <<"Pressure transmitter PT-101">>, <<"is located on">>, <<"the discharge line">>, #{}),
    {ok, Id} = eagent_triples:add(<<"pump">>, <<"pressure transmitter pt-101">>, <<"Is located on">>, <<"the discharge line">>, #{}),
    {ok, _} = eagent_triples:add(<<"pump">>, <<"Pump P-301">>, <<"has seal kit">>, <<"SK-7731">>, #{}),
    {ok, _} = eagent_triples:add(<<"other">>, <<"PT-101">>, <<"reads">>, <<"4 bar">>, #{}),
    ?assertEqual(2, length(eagent_triples:list(<<"pump">>, undefined))),
    %% the tag however written; only this domain's
    [#{subject := <<"Pressure transmitter PT-101">>}] = eagent_triples:facts(<<"pump">>, <<"Where is pt_101?">>, 5),
    [#{object := <<"SK-7731">>}] = eagent_triples:facts(<<"pump">>, <<"Which seal kit does the pump P-301 need?">>, 5),
    ?assertEqual([], eagent_triples:facts(<<"pump">>, <<"What is the weather?">>, 5)),
    ?assertMatch({error, _}, eagent_triples:add(<<"pump">>, <<"">>, <<"p">>, <<"o">>, #{})).

removal() ->
    {ok, _} = eagent_triples:add(<<"valve">>, <<"V-1">>, <<"opens at">>, <<"3 bar">>, #{source => <<"v.md">>}),
    {ok, _} = eagent_triples:add(<<"valve">>, <<"V-1">>, <<"closes at">>, <<"1 bar">>, #{source => <<"w.md">>}),
    ?assertEqual({ok, 1}, eagent_triples:delete_source(<<"valve">>, <<"v.md">>)),
    [#{predicate := <<"closes at">>} = T] = eagent_triples:list(<<"valve">>, undefined),
    ok = eagent_triples:delete(<<"valve">>, maps:get(id, T)),
    ?assertEqual([], eagent_triples:list(<<"valve">>, undefined)),
    {ok, _} = eagent_triples:add(<<"gone">>, <<"X">>, <<"is">>, <<"Y">>, #{}),
    ok = eagent_triples:delete_domain(<<"gone">>),
    ?assertEqual([], eagent_triples:list(<<"gone">>, undefined)).

extraction() ->
    meck:expect(learn_llm, chat, fun(_M, _Sys, Passage, _O) ->
        case binary:match(Passage, <<"seal">>) of
            nomatch -> {ok, <<"{\"triples\": []}">>};
            _ -> {ok, <<"{\"triples\": [[\"Seal\", \"is replaced every\", \"4000 h\"]]}">>}
        end end),
    ok = eagent_triples:extract(<<"boiler">>, <<"manual.md">>, <<"# Manual\n\n## Seals\n\nThe seal is replaced every 4000 h.">>),
    ok = eagent_triples:extract(<<"boiler">>, <<"correction:run1">>, <<"The seal kit is SK-1. The seal matters.">>),
    wait_idle(50),
    Ts = eagent_triples:list(<<"boiler">>, undefined),
    ?assertEqual(1, length(Ts)),           %% the same fact from both: kept once, from the first source
    [#{source := <<"manual.md">>, from := document}] = Ts.

wait_idle(0) -> error(still_extracting);
wait_idle(N) ->
    case eagent_triples:pending() of
        0 -> ok;
        _ -> timer:sleep(20), wait_idle(N - 1)
    end.

enabled_test_() ->
    {setup,
     fun() ->
         Dir = filename:join(element(2, file:get_cwd()), "_build/test/triples_p_" ++ integer_to_list(os:system_time(microsecond))),
         os:putenv("AGENTS_PROFILES_DIR", Dir),
         [catch gen_server:stop(M) || M <- [device_profiles, agent_tools], whereis(M) =/= undefined],
         {ok, T} = agent_tools:start_link(#{}), unlink(T),
         {ok, P} = device_profiles:start_link(), unlink(P),
         {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"kg-on">>, <<"name">> => <<"On">>, <<"kind">> => <<"device">>,
                                                 <<"knowledge_graph">> => true}),
         {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"kg-off">>, <<"name">> => <<"Off">>, <<"kind">> => <<"device">>}),
         {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"kg-shared">>, <<"name">> => <<"Shared">>, <<"kind">> => <<"device">>,
                                                 <<"knowledge_graph">> => true, <<"docs_domain">> => <<"plant-docs">>}),
         Dir
     end,
     fun(Dir) -> [gen_server:stop(M) || M <- [device_profiles, agent_tools]], os:unsetenv("AGENTS_PROFILES_DIR"), file:del_dir_r(Dir) end,
     [{"an instance asks for triples in its profile", fun() ->
          ?assert(eagent_triples:enabled_for(<<"kg-on">>)),
          ?assertNot(eagent_triples:enabled_for(<<"kg-off">>)),
          ?assert(eagent_triples:enabled_for(<<"plant-docs">>)),
          ?assertNot(eagent_triples:enabled_for(<<"nobody">>)),
          ?assertMatch({error, _}, catch device_profiles:put_profile(#{<<"id">> => <<"kg-bad">>, <<"name">> => <<"B">>,
                                                                       <<"kind">> => <<"device">>, <<"knowledge_graph">> => <<"yes">>}))
      end}]}.
