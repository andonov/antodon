%%% knowledge_base_tool_test.erl — knowledge_base_retrieval over the vector store
%%%
%%% Real vecstore (snapshots in a temp dir, via AGENTS_VECTORDB_DIR) and a
%%% local OpenAI-compatible embeddings server with deterministic vectors.
-module(knowledge_base_tool_test).
-include_lib("eunit/include/eunit.hrl").

kb_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [
        {"finds the most relevant chunk",        fun ranks_relevant_chunk_first/0},
        {"returns text, score and metadata",     fun result_shape/0},
        {"unknown domain lists available ones",  fun unknown_domain/0},
        {"unknown domain creates nothing",       fun unknown_domain_side_effects/0},
        {"a search returns the domain's facts about what it names", fun facts_beside_passages/0},
        {"an instance's own empty domain: no documentation yet, no error", fun own_empty_domain/0},
        {"max_results is clamped",               fun clamps_max_results/0},
        {"persisted domains survive a restart",  fun persisted_domains_listed/0},
        {"no embeddings: found by its words",    fun embeddings_unavailable/0},
        {"ingest chunks and replaces a source",  fun ingest_document/0},
        {"failed ingest keeps old chunks",       fun ingest_failure_keeps_old_chunks/0}
     ] end}.

setup() ->
    Dir = filename:join(scratch(), "kb_tool_test_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    os:putenv("AGENTS_VECTORDB_DIR", Dir),
    application:load(vecstore),
    {ok, _} = application:ensure_all_started(vecstore),

    ok = fake_embeddings_server:start(),
    os:putenv("EMBEDDINGS_BASE_URL", fake_embeddings_server:base_url()),
    os:putenv("EMBEDDINGS_MODEL", "test-embed"),

    {ok, Vks} = vector_knowledge_store:start_link(), unlink(Vks),
    {ok, Tools} = agent_tools:start_link(#{}), unlink(Tools),
    os:putenv("AGENTS_STATS_DIR", Dir),
    {ok, Tr} = eagent_triples:start_link(), unlink(Tr),

    ok = vector_knowledge_store:index_document(pump_x200, <<"c1">>,
        <<"Pump pressure above 6 bar: close the bypass valve, then check pump seals.">>,
        #{<<"source">> => <<"x200-manual.pdf">>, <<"page">> => 41}),
    ok = vector_knowledge_store:index_document(pump_x200, <<"c2">>,
        <<"Firmware update: hold reset for 10 s, then flash firmware over the network.">>,
        #{<<"source">> => <<"x200-manual.pdf">>, <<"page">> => 77}),
    ok = vector_knowledge_store:index_document(pump_x200, <<"c3">>,
        <<"Temperature sensor error E12 means the probe is disconnected.">>,
        #{<<"source">> => <<"x200-errors.md">>}),
    #{dir => Dir, tools => Tools}.

cleanup(#{dir := Dir, tools := Tools}) ->
    gen_server:stop(Tools),
    catch gen_server:stop(eagent_triples),
    os:unsetenv("AGENTS_STATS_DIR"),
    catch gen_server:stop(vector_knowledge_store),
    fake_embeddings_server:stop(),
    application:stop(vecstore),
    [os:unsetenv(V) || V <- ["AGENTS_VECTORDB_DIR", "EMBEDDINGS_BASE_URL", "EMBEDDINGS_MODEL"]],
    file:del_dir_r(Dir).

ranks_relevant_chunk_first() ->
    #{<<"results">> := [Top | _]} =
        search(<<"pump_x200">>, <<"how do I flash new firmware after a reset">>, 3),
    ?assertEqual(<<"c2">>, maps:get(<<"id">>, Top)).

result_shape() ->
    #{<<"domain">> := <<"pump_x200">>, <<"results">> := Results} =
        search(<<"pump_x200">>, <<"pressure too high on the pump">>, 1),
    ?assertMatch([#{<<"id">> := <<"c1">>,
                    <<"text">> := <<"Pump pressure above 6 bar", _/binary>>,
                    <<"metadata">> := #{<<"source">> := <<"x200-manual.pdf">>, <<"page">> := 41}}],
                 Results),
    [#{<<"score">> := Score, <<"metadata">> := Meta}] = Results,
    ?assert(Score > 0.5 andalso Score =< 1.0),
    ?assertNot(maps:is_key(<<"text">>, Meta)).

unknown_domain() ->
    ?assertMatch({error, {unknown_domain, <<"pump_x999">>,
                          #{<<"available_domains">> := [<<"pump_x200">>]}}},
                 run(<<"pump_x999">>, <<"pressure">>, 3)).

unknown_domain_side_effects() ->
    Name = <<"made_up_domain_9b1f2e">>,
    _ = run(Name, <<"anything">>, 3),
    ?assertError(badarg, binary_to_existing_atom(Name, utf8)),
    ?assertEqual([pump_x200], vector_knowledge_store:list_domains()).

clamps_max_results() ->
    #{<<"results">> := R1} = search(<<"pump_x200">>, <<"pump">>, 0),
    ?assertEqual(1, length(R1)),
    #{<<"results">> := R2} = search(<<"pump_x200">>, <<"pump">>, 500),
    ?assertEqual(3, length(R2)).

%% A fresh vector_knowledge_store has no domains in memory; the one indexed
%% above must still be found through its DETS file.
persisted_domains_listed() ->
    vecstore:sync(vkb_pump_x200),
    gen_server:stop(vector_knowledge_store),
    {ok, Pid} = vector_knowledge_store:start_link(), unlink(Pid),
    ?assertEqual([pump_x200], vector_knowledge_store:list_domains()),
    ?assert(vector_knowledge_store:domain_exists(<<"pump_x200">>)),
    #{<<"results">> := [Top | _]} = search(<<"pump_x200">>, <<"temperature error">>, 1),
    ?assertEqual(<<"c3">>, maps:get(<<"id">>, Top)).

embeddings_unavailable() ->
    os:unsetenv("EMBEDDINGS_BASE_URL"),
    try
        %% a search still answers, by the words (indexing needs the embeddings)
        {ok, Json} = run(<<"pump_x200">>, <<"pressure">>, 3),
        #{<<"results">> := [#{<<"metadata">> := #{<<"match">> := <<"keywords">>}, <<"text">> := T} | _]} = json:decode(Json),
        ?assertNotEqual(nomatch, binary:match(string:lowercase(T), <<"pressure">>)),
        ?assertEqual({error, {embeddings_not_configured, base_url}},
                     vector_knowledge_store:index_document(pump_x200, <<"c4">>, <<"x">>))
    after
        os:putenv("EMBEDDINGS_BASE_URL", fake_embeddings_server:base_url())
    end.

%% Whole-document ingest: chunks land with source/heading metadata, the data
%% dir comes from AGENTS_VECTORDB_DIR, and re-ingesting replaces old chunks.
ingest_document() ->
    V1 = <<"# Valve V7\n\n## Pressure\n\nV7 opens at 4 bar pressure.\n\n"
           "## Firmware\n\nV7 firmware reset: hold the button.\n">>,
    {ok, #{chunks := 2, replaced := 0}} =
        vector_knowledge_store:ingest(<<"valve_v7">>, <<"v7.md">>, V1, #{metadata => #{<<"rev">> => 1}}),
    ?assert(filelib:is_regular(filename:join(os:getenv("AGENTS_VECTORDB_DIR"), "vkb_valve_v7.vst"))),
    #{<<"results">> := [Top | _]} = search(<<"valve_v7">>, <<"firmware reset">>, 1),
    ?assertMatch(#{<<"id">> := <<"v7.md#1">>,
                   <<"metadata">> := #{<<"source">> := <<"v7.md">>,
                                       <<"heading">> := <<"Valve V7 > Firmware">>,
                                       <<"chunk">> := 1, <<"rev">> := 1}}, Top),
    V2 = <<"# Valve V7\n\nV7 replaced by V8; see the V8 pressure manual.\n">>,
    ?assertEqual({ok, #{chunks => 1, replaced => 2}},
                 vector_knowledge_store:ingest(<<"valve_v7">>, <<"v7.md">>, V2, #{})),
    #{<<"results">> := All} = search(<<"valve_v7">>, <<"firmware pressure">>, 10),
    ?assertEqual([<<"v7.md#0">>], [maps:get(<<"id">>, R) || R <- All]),
    %% the domain's documents, as the web interface lists them
    ?assertEqual({ok, [#{<<"source">> => <<"v7.md">>, <<"chunks">> => 1}]}, vector_knowledge_store:sources(<<"valve_v7">>)),
    ?assertEqual({ok, 1}, vector_knowledge_store:delete_source(<<"valve_v7">>, <<"v7.md">>)),
    ?assertEqual({ok, []}, vector_knowledge_store:sources(<<"valve_v7">>)).

ingest_failure_keeps_old_chunks() ->
    {ok, _} = vector_knowledge_store:ingest(<<"valve_v9">>, <<"v9.txt">>, <<"pressure limit 3 bar">>, #{}),
    os:unsetenv("EMBEDDINGS_BASE_URL"),
    try
        ?assertMatch({error, {embeddings_not_configured, _}},
                     vector_knowledge_store:ingest(<<"valve_v9">>, <<"v9.txt">>, <<"new text">>, #{}))
    after
        os:putenv("EMBEDDINGS_BASE_URL", fake_embeddings_server:base_url())
    end,
    #{<<"results">> := [#{<<"text">> := <<"pressure limit 3 bar">>}]} =
        search(<<"valve_v9">>, <<"pressure">>, 5).

%% -- helpers ----------------------------------------------------------------

run(Domain, Query, Max) ->
    agent_tools:execute_tool(knowledge_base_retrieval,
        #{<<"domain">> => Domain, <<"query">> => Query, <<"max_results">> => Max}).

search(Domain, Query, Max) ->
    {ok, Json} = run(Domain, Query, Max),
    jsx:decode(Json, [return_maps]).

scratch() ->
    {ok, Cwd} = file:get_cwd(),
    filename:join(Cwd, "_build/test").

%% an instance with no documents yet: its search is an empty answer, not an
%% error (a run that looked is still learned from) and names no other domain
own_empty_domain() ->
    Dir = filename:join(os:getenv("AGENTS_VECTORDB_DIR"), "profiles_" ++ integer_to_list(erlang:unique_integer([positive]))),
    os:putenv("AGENTS_PROFILES_DIR", Dir),
    {ok, P} = device_profiles:start_link(), unlink(P),
    try
        {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"tank-new">>, <<"name">> => <<"New tank">>,
                                                <<"kind">> => <<"device">>}),
        put(eagent_agent_id, <<"profile-tank-new">>),
        {ok, Json} = agent_tools:execute_tool(knowledge_base_retrieval, #{<<"query">> => <<"overflow limit">>}),
        R = jsx:decode(Json, [return_maps]),
        ?assertMatch(#{<<"domain">> := <<"tank-new">>, <<"results">> := [], <<"note">> := _}, R),
        ?assertNot(maps:is_key(<<"available_domains">>, R)),
        %% another domain that does not exist is still an error
        erase(eagent_agent_id),
        ?assertMatch({error, {unknown_domain, _, _}},
                     agent_tools:execute_tool(knowledge_base_retrieval, #{<<"domain">> => <<"tank-new">>, <<"query">> => <<"x">>}))
    after
        erase(eagent_agent_id),
        gen_server:stop(device_profiles),
        os:unsetenv("AGENTS_PROFILES_DIR")
    end.

%% the knowledge triples about what the question names come with the passages
facts_beside_passages() ->
    {ok, _} = eagent_triples:add(<<"pump_x200">>, <<"Bypass valve BV-2">>, <<"opens at">>, <<"6 bar">>, #{}),
    R = search(<<"pump_x200">>, <<"When does the bypass valve open?">>, 2),
    ?assertMatch(#{<<"facts">> := [[<<"Bypass valve BV-2">>, <<"opens at">>, <<"6 bar">>]]}, R),
    %% nothing named: no facts key
    ?assertNot(maps:is_key(<<"facts">>, search(<<"pump_x200">>, <<"firmware">>, 1))).
