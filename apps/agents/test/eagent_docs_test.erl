%%% eagent_docs_test.erl — documents kept whole (eagent_docs): created, read,
%%% searched by words and meaning, edited with versions and conflicts,
%%% imported from Word and PDF (eagent_doc_extract), and edited by an
%%% instance: at once without an owner, after approval with one.
-module(eagent_docs_test).
-include_lib("eunit/include/eunit.hrl").

-define(D, <<"pump-x200">>).
-define(MANUAL, <<"# X200 manual\n\nThe X200 is a centrifugal pump.\n\n"
                  "## Maintenance\n\nGrease the bearings every 500 hours.\n\n### Seals\n\nReplace the seals yearly.\n\n"
                  "## Faults\n\nHigh outlet pressure: check the outlet valve.\n\n"
                  "```\n# not a heading\n```\n">>).

%% -- edits on a text (eagent_doc_edit) -------------------------------------------

section_test() ->
    {ok, T} = eagent_doc_edit:edit(?MANUAL, #{op => <<"section">>, section => <<"maintenance">>,
                                              text => <<"Grease every 400 hours.">>}),
    ?assertEqual(nomatch, binary:match(T, <<"500 hours">>)),
    %% its subsection went with it; the next section stays
    ?assertEqual(nomatch, binary:match(T, <<"Seals">>)),
    ?assertMatch({_, _}, binary:match(T, <<"## Maintenance\n\nGrease every 400 hours.\n\n## Faults">>)),
    ?assertEqual({ok, <<"### Seals\n\nReplace the seals yearly.\n">>}, eagent_doc_edit:section(?MANUAL, <<"Seals">>)),
    %% a heading inside a code fence is not one
    ?assertEqual([<<"X200 manual">>, <<"Maintenance">>, <<"Seals">>, <<"Faults">>],
                 [H || #{heading := H} <- eagent_doc_edit:sections(?MANUAL)]),
    {error, Why} = eagent_doc_edit:edit(?MANUAL, #{op => <<"section">>, section => <<"Wiring">>, text => <<"x">>}),
    ?assertMatch({_, _}, binary:match(Why, <<"Maintenance">>)).

find_replace_test() ->
    T = <<"valve A open; valve B open">>,
    ?assertMatch({error, <<"the text to find occurs 2 times", _/binary>>},
                 eagent_doc_edit:edit(T, #{op => <<"find_replace">>, find => <<"open">>, replace => <<"shut">>})),
    ?assertEqual({ok, <<"valve A shut; valve B shut">>},
                 eagent_doc_edit:edit(T, #{op => <<"find_replace">>, find => <<"open">>, replace => <<"shut">>, all => true})),
    ?assertEqual({ok, <<"valve A shut; valve B open">>},
                 eagent_doc_edit:edit(T, #{op => <<"find_replace">>, find => <<"A open">>, replace => <<"A shut">>})),
    ?assertMatch({error, _}, eagent_doc_edit:edit(T, #{op => <<"find_replace">>, find => <<"C">>, replace => <<"D">>})).

append_test() ->
    ?assertEqual({ok, <<"a\n\nb">>}, eagent_doc_edit:edit(<<"a\n">>, #{op => <<"append">>, text => <<"b">>})),
    {ok, T} = eagent_doc_edit:edit(?MANUAL, #{op => <<"append">>, section => <<"Seals">>, text => <<"Noise: cavitation.">>}),
    ?assertMatch({_, _}, binary:match(T, <<"Replace the seals yearly.\n\nNoise: cavitation.\n\n## Faults">>)).

%% -- files (eagent_doc_extract) -------------------------------------------------------

docx_test() ->
    Xml = <<"<?xml version=\"1.0\"?><w:document><w:body>"
            "<w:p><w:pPr><w:pStyle w:val=\"Heading1\"/></w:pPr><w:r><w:t>Pump &amp; seals</w:t></w:r></w:p>"
            "<w:p><w:r><w:t xml:space=\"preserve\">Torque </w:t></w:r><w:r><w:t>40 Nm</w:t></w:r></w:p>"
            "<w:p><w:pPr><w:numPr><w:ilvl w:val=\"0\"/></w:numPr></w:pPr><w:r><w:t>check daily</w:t></w:r></w:p>"
            "</w:body></w:document>">>,
    {ok, {_, Zip}} = zip:create("x.docx", [{"word/document.xml", Xml}], [memory]),
    ?assertEqual(docx, eagent_doc_extract:kind(undefined, <<"spec.docx">>)),
    {ok, Text, markdown} = eagent_doc_extract:extract(docx, Zip),
    ?assertEqual(<<"# Pump & seals\n\nTorque 40 Nm\n\n- check daily">>, Text),
    ?assertMatch({error, _}, eagent_doc_extract:extract(docx, <<"not a zip">>)).

pdf_test() ->
    Content = <<"BT /F1 12 Tf 72 720 Td (Grease the bearings every 500 hours.) Tj T* "
                "[(Replace) -250 (the seals \\(yearly\\).)] TJ ET">>,
    for_both(fun(Pdf) ->
        {ok, Text, text} = eagent_doc_extract:extract(pdf, Pdf),
        ?assertEqual(<<"Grease the bearings every 500 hours.\nReplace the seals (yearly).">>, Text)
    end, [pdf(Content, false), pdf(Content, true)]),
    ?assertEqual(pdf, eagent_doc_extract:kind(<<"application/pdf">>, <<"upload">>)).

for_both(F, L) -> [F(X) || X <- L].

pdf(Content, Compress) ->
    {Data, Filter} = case Compress of
        true -> {zlib:compress(Content), <<" /Filter /FlateDecode">>};
        false -> {Content, <<>>}
    end,
    iolist_to_binary([<<"%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\n4 0 obj\n<< /Length ">>,
                      integer_to_binary(byte_size(Data)), Filter, <<" >>\nstream\n">>, Data,
                      <<"\nendstream\nendobj\ntrailer\n<< /Root 1 0 R >>\n%%EOF\n">>]).

%% -- the store ----------------------------------------------------------------------------

store_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [
        {"create, read, list", fun create_read/0},
        {"edits make versions; a stale base_version is refused", fun versions_conflict/0},
        {"kept on disk: found again after a restart", fun restart/0},
        {"search: by words and by meaning, one hit per document", fun search/0},
        {"knowledge_base_retrieval finds the new text after an edit", fun reindexed/0},
        {"import: a Word file, then a new version of it", fun import/0},
        {"an instance without an owner edits at once", as(<<"free-pump">>, fun agent_direct/0)},
        {"an instance with an owner: the edit waits, then is made", as(<<"owned-pump">>, fun agent_approval/0)}
     ] end}.

as(Id, F) -> fun() -> put(eagent_agent_id, <<"profile-", Id/binary>>), F() end.

setup() ->
    Dir = filename:join(scratch(), "eagent_docs_test_" ++ integer_to_list(erlang:unique_integer([positive]))),
    [ok = filelib:ensure_dir(filename:join([Dir, Sub, "x"])) || Sub <- ["vectordb", "stats", "docs", "profiles"]],
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_VECTORDB_DIR", "vectordb"},
                                                          {"AGENTS_PROFILES_DIR", "profiles"},
                                                          {"AGENTS_STATS_DIR", "stats"},
                                                          {"AGENTS_DOCS_DIR", "docs"}]],
    application:load(vecstore),
    {ok, _} = application:ensure_all_started(vecstore),
    ok = fake_embeddings_server:start(),
    os:putenv("EMBEDDINGS_BASE_URL", fake_embeddings_server:base_url()),
    os:putenv("EMBEDDINGS_MODEL", "test-embed"),
    Pids = [start(M) || M <- [agent_tools, vector_knowledge_store, device_profiles, eagent_stats, eagent_events,
                              eagent_approvals, eagent_docs]],
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"free-pump">>, <<"name">> => <<"Free pump">>}),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"owned-pump">>, <<"name">> => <<"Owned pump">>,
                                            <<"owner">> => #{<<"name">> => <<"Maintenance lead">>}}),
    #{dir => Dir, pids => Pids}.

cleanup(#{dir := Dir, pids := Pids}) ->
    [catch gen_server:stop(P) || P <- [whereis(eagent_docs) | lists:reverse(Pids)]],
    fake_embeddings_server:stop(),
    application:stop(vecstore),
    [os:unsetenv(V) || V <- ["AGENTS_VECTORDB_DIR", "AGENTS_PROFILES_DIR", "AGENTS_STATS_DIR", "AGENTS_DOCS_DIR",
                             "EMBEDDINGS_BASE_URL", "EMBEDDINGS_MODEL"]],
    file:del_dir_r(Dir).

create_read() ->
    {ok, M} = eagent_docs:create(?D, #{title => <<"X200 manual">>, text => ?MANUAL, tags => [<<"manual">>]}, <<"anna">>),
    ?assertMatch(#{<<"id">> := <<"x200-manual.md">>, <<"version">> := 1, <<"created_by">> := <<"anna">>,
                   <<"index">> := #{<<"status">> := <<"indexed">>}}, M),
    ?assertMatch({ok, #{<<"text">> := ?MANUAL}}, eagent_docs:get(?D, <<"x200-manual.md">>)),
    %% the same title again: another id; the same id again: refused
    {ok, #{<<"id">> := <<"x200-manual-2.md">>}} = eagent_docs:create(?D, #{title => <<"X200 manual">>}, <<"anna">>),
    ?assertEqual({error, {exists, <<"x200-manual.md">>}},
                 eagent_docs:create(?D, #{id => <<"x200-manual.md">>, title => <<"x">>}, <<"anna">>)),
    ?assertMatch({error, {invalid, _}}, eagent_docs:create(?D, #{id => <<"../etc">>, title => <<"x">>}, <<"anna">>)),
    ?assertMatch({error, {invalid, _}}, eagent_docs:create(<<"Bad Domain">>, #{title => <<"x">>}, <<"anna">>)),
    ?assertEqual([<<"x200-manual.md">>], [I || #{<<"id">> := I} <- eagent_docs:list(?D, #{tag => <<"manual">>})]),
    ok = eagent_docs:delete(?D, <<"x200-manual-2.md">>, <<"anna">>),
    ?assertEqual({error, not_found}, eagent_docs:get(?D, <<"x200-manual-2.md">>)).

versions_conflict() ->
    Id = <<"x200-manual.md">>,
    {ok, #{<<"version">> := 2}} = eagent_docs:update(?D, Id, #{op => <<"find_replace">>, find => <<"500 hours">>,
                                                               replace => <<"400 hours">>},
                                                     #{base_version => 1, by => <<"ben">>}),
    %% made on version 1 too: refused, nothing overwritten
    ?assertEqual({error, {conflict, 2}},
                 eagent_docs:update(?D, Id, #{op => <<"append">>, text => <<"x">>}, #{base_version => 1, by => <<"cy">>})),
    ?assertMatch({error, {invalid, _}}, eagent_docs:update(?D, Id, #{op => <<"find_replace">>, find => <<"absent">>,
                                                                    replace => <<"x">>}, #{})),
    {ok, #{<<"version">> := 3, <<"title">> := <<"X200 pump manual">>}} =
        eagent_docs:update(?D, Id, #{title => <<"X200 pump manual">>}, #{by => <<"ben">>}),
    {ok, [#{<<"version">> := 3}, #{<<"version">> := 2, <<"by">> := <<"ben">>, <<"note">> := Note}, #{<<"version">> := 1}]} =
        eagent_docs:versions(?D, Id),
    ?assertMatch({_, _}, binary:match(Note, <<"500 hours">>)),
    ?assertMatch({ok, #{<<"text">> := ?MANUAL, <<"current_version">> := 3}}, eagent_docs:get(?D, Id, 1)),
    {ok, #{<<"version">> := 4}} = eagent_docs:restore(?D, Id, 1, <<"ben">>),
    ?assertMatch({ok, #{<<"text">> := ?MANUAL}}, eagent_docs:get(?D, Id)).

restart() ->
    ok = gen_server:stop(eagent_docs),
    {ok, Pid} = eagent_docs:start_link(),
    unlink(Pid),
    ?assertMatch({ok, #{<<"version">> := 4, <<"title">> := <<"X200 pump manual">>, <<"text">> := ?MANUAL}},
                 eagent_docs:get(?D, <<"x200-manual.md">>)).

search() ->
    {ok, _} = eagent_docs:create(?D, #{title => <<"Commissioning">>, text => <<"Fill the casing before the first start.">>},
                                 <<"anna">>),
    [#{<<"id">> := <<"x200-manual.md">>, <<"section">> := <<"Maintenance">>, <<"snippet">> := Sn} | _] =
        eagent_docs:search(?D, <<"bearings grease">>, #{}),
    ?assertMatch({_, _}, binary:match(Sn, <<"Grease the bearings">>)),
    ?assertMatch([#{<<"id">> := <<"commissioning.md">>} | _], eagent_docs:search(?D, <<"casing">>, #{})),
    %% one hit per document, however many of its chunks match
    Ids = [I || #{<<"id">> := I} <- eagent_docs:search(?D, <<"the">>, #{k => 10})],
    ?assertEqual(lists:usort(Ids), lists:sort(Ids)).

reindexed() ->
    {ok, _} = eagent_docs:update(?D, <<"commissioning.md">>, #{op => <<"replace">>, text => <<"Vent the impeller housing.">>},
                                 #{by => <<"ben">>}),
    {ok, Hits} = vector_knowledge_store:search(?D, <<"Vent the impeller housing.">>, 10),
    Texts = [T || {_, _, #{<<"source">> := <<"commissioning.md">>, <<"text">> := T}} <- Hits],
    ?assertEqual([<<"Vent the impeller housing.">>], Texts).

import() ->
    Xml = <<"<w:document><w:body><w:p><w:r><w:t>Spare parts: seal kit SK-2.</w:t></w:r></w:p></w:body></w:document>">>,
    {ok, {_, Zip}} = zip:create("p.docx", [{"word/document.xml", Xml}], [memory]),
    {ok, #{<<"id">> := Id, <<"version">> := 1, <<"metadata">> := #{<<"imported_as">> := <<"docx">>}}} =
        eagent_docs:import(?D, <<"Spare parts.docx">>, undefined, Zip, #{}),
    ?assertEqual(<<"spare-parts.md">>, Id),
    {ok, {_, Zip2}} = zip:create("p.docx", [{"word/document.xml", binary:replace(Xml, <<"SK-2">>, <<"SK-3">>)}], [memory]),
    {ok, #{<<"version">> := 2}} = eagent_docs:import(?D, <<"Spare parts.docx">>, undefined, Zip2, #{}),
    ?assertMatch([#{<<"id">> := Id} | _], eagent_docs:search(?D, <<"SK-3">>, #{})).

%% -- an instance's tools ------------------------------------------------------------------------

agent_direct() ->
    {ok, #{<<"created">> := Id}} = tool(doc_create, #{<<"title">> => <<"Bearing log">>,
                                                      <<"text">> => <<"# Bearing log\n\n## Findings\n\nnone yet">>}),
    {ok, #{<<"version">> := 1, <<"sections">> := [<<"Bearing log">>, <<"Findings">>]}} = tool(doc_read, #{<<"id">> => Id}),
    {ok, #{<<"edited">> := Id, <<"version">> := 2}} =
        tool(doc_edit, #{<<"id">> => Id, <<"op">> => <<"section">>, <<"section">> => <<"Findings">>,
                         <<"text">> => <<"Bearing 2 runs 8 °C warmer."/utf8>>}),
    {ok, #{<<"text">> := T}} = tool(doc_read, #{<<"id">> => Id, <<"section">> => <<"Findings">>}),
    ?assertMatch({_, _}, binary:match(T, <<"8 °C warmer"/utf8>>)),
    {ok, #{<<"results">> := [#{<<"id">> := Id} | _]}} = tool(doc_search, #{<<"query">> => <<"warmer bearing">>}),
    %% a bad edit is said at once
    ?assertMatch({error, <<"the text to find is not", _/binary>>},
                 tool(doc_edit, #{<<"id">> => Id, <<"op">> => <<"find_replace">>, <<"find">> => <<"absent">>,
                                  <<"replace">> => <<"x">>})).

agent_approval() ->
    {ok, #{<<"created">> := Id}} = tool(doc_create, #{<<"title">> => <<"Runbook">>, <<"text">> => <<"Step 1: stop the pump.">>}),
    {ok, #{<<"status">> := <<"awaiting_approval">>, <<"approval">> := Appr}} =
        tool(doc_edit, #{<<"id">> => Id, <<"op">> => <<"append">>, <<"text">> => <<"Step 2: close the valve.">>,
                         <<"note">> => <<"a missing step">>}),
    %% nothing changed until the owner decides
    ?assertMatch({ok, #{<<"version">> := 1}}, eagent_docs:get(<<"owned-pump">>, Id)),
    {ok, #{status := <<"executed">>, result := #{<<"version">> := 2}}} =
        eagent_approvals:decide(Appr, approve, <<"Maintenance lead">>, null),
    {ok, #{<<"text">> := <<"Step 1: stop the pump.\n\nStep 2: close the valve.">>, <<"updated_by">> := <<"agent:owned-pump">>}} =
        eagent_docs:get(<<"owned-pump">>, Id),
    %% approved after someone else changed it: not applied
    {ok, #{<<"approval">> := Appr2}} =
        tool(doc_edit, #{<<"id">> => Id, <<"op">> => <<"append">>, <<"text">> => <<"Step 3: lock out.">>}),
    {ok, _} = eagent_docs:update(<<"owned-pump">>, Id, #{title => <<"Pump runbook">>}, #{by => <<"anna">>}),
    ?assertMatch({ok, #{status := <<"failed">>}}, eagent_approvals:decide(Appr2, approve, <<"Maintenance lead">>, null)).

tool(Name, Args) -> agent_tools:execute_tool(Name, Args).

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
