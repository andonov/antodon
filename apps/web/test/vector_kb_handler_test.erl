%%% vector_kb_handler_test.erl — /api/knowledge/vector/* over real HTTP
-module(vector_kb_handler_test).
-include_lib("eunit/include/eunit.hrl").

-define(L, vector_kb_handler_test_listener).

http_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [
        {"ingest JSON document",               fun ingest_json/0},
        {"ingest raw markdown file",           fun ingest_raw/0},
        {"search returns chunk metadata",      fun search_after_ingest/0},
        {"invalid domain name rejected",       fun invalid_domain/0},
        {"missing fields rejected",            fun missing_fields/0},
        {"bad options rejected",               fun bad_options/0},
        {"unknown domain is 404, creates none", fun unknown_domain_404/0},
        {"delete by source",                   fun delete_source/0},
        {"delete a chunk by its id (a '#' in a URL)", fun delete_by_id/0},
        {"delete a whole domain, its file too", fun delete_domain/0},
        {"a domain's triples: add, list, by entity, delete, extract", fun triples/0},
        {"embeddings misconfig is a 503",      fun embeddings_503/0}
     ] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/kb_http_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    os:putenv("AGENTS_VECTORDB_DIR", Dir),
    application:load(vecstore),
    {ok, _} = application:ensure_all_started(vecstore),
    ok = fake_embeddings_server:start(),
    os:putenv("EMBEDDINGS_BASE_URL", fake_embeddings_server:base_url()),
    os:putenv("EMBEDDINGS_MODEL", "test-embed"),
    {ok, Vks} = vector_knowledge_store:start_link(), unlink(Vks),
    os:putenv("AGENTS_STATS_DIR", Dir),
    {ok, Tr} = eagent_triples:start_link(), unlink(Tr),
    meck:new(learn_llm, [passthrough, no_link]),
    meck:new(learn_llm_cfg, [passthrough, no_link]),
    meck:expect(learn_llm_cfg, model, fun() -> <<"m">> end),
    meck:expect(learn_llm, chat, fun(_, _, _, _) -> {ok, <<"{\"triples\": [[\"Valve V-9\", \"opens at\", \"5 bar\"]]}">>} end),
    Routes = [{"/api/knowledge/vector/ingest", vector_kb_handler, []},
              {"/api/knowledge/vector/search", vector_kb_handler, []},
              {"/api/knowledge/vector/domains", vector_kb_handler, []},
              {"/api/knowledge/vector/:domain/triples/:tid", vector_kb_handler, []},
              {"/api/knowledge/vector/:domain/:id", vector_kb_handler, []},
              {"/api/knowledge/vector/:domain", vector_kb_handler, []}],
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', Routes}])}}),
    Dir.

cleanup(Dir) ->
    cowboy:stop_listener(?L),
    catch gen_server:stop(vector_knowledge_store),
    catch gen_server:stop(eagent_triples),
    meck:unload(),
    os:unsetenv("AGENTS_STATS_DIR"),
    fake_embeddings_server:stop(),
    application:stop(vecstore),
    [os:unsetenv(V) || V <- ["AGENTS_VECTORDB_DIR", "EMBEDDINGS_BASE_URL", "EMBEDDINGS_MODEL"]],
    file:del_dir_r(Dir).

ingest_json() ->
    {200, #{<<"chunks">> := 2, <<"replaced">> := 0, <<"source">> := <<"pump.md">>}} =
        post_json("/api/knowledge/vector/ingest",
                  #{domain => <<"pump_a1">>, source => <<"pump.md">>,
                    text => <<"# Pump A1\n\n## Pressure\n\nMax pressure 6 bar.\n\n"
                              "## Firmware\n\nReset firmware by holding the button.\n">>,
                    metadata => #{<<"vendor">> => <<"acme">>}}).

ingest_raw() ->
    Md = <<"# Pump A1 network\n\nThe pump joins the network over DHCP.\n">>,
    {200, #{<<"chunks">> := 1}} =
        request(post, "/api/knowledge/vector/ingest?domain=pump_a1&source=network.md",
                "text/markdown", Md).

search_after_ingest() ->
    {200, #{<<"results">> := [Top | _]}} =
        post_json("/api/knowledge/vector/search",
                  #{domain => <<"pump_a1">>, query => <<"firmware reset">>, k => 1}),
    ?assertMatch(#{<<"id">> := <<"pump.md#1">>,
                   <<"metadata">> := #{<<"heading">> := <<"Pump A1 > Firmware">>,
                                       <<"vendor">> := <<"acme">>}}, Top).

invalid_domain() ->
    {400, #{<<"error">> := <<"invalid domain name", _/binary>>}} =
        post_json("/api/knowledge/vector/ingest",
                  #{domain => <<"../etc">>, source => <<"x.md">>, text => <<"x">>}).

missing_fields() ->
    {400, #{<<"error">> := <<"source required">>}} =
        post_json("/api/knowledge/vector/ingest", #{domain => <<"pump_a1">>, text => <<"x">>}),
    {400, #{<<"error">> := <<"invalid json">>}} =
        request(post, "/api/knowledge/vector/ingest", "application/json", <<"{nope">>).

bad_options() ->
    {400, #{<<"error">> := <<"format must be markdown or text">>}} =
        post_json("/api/knowledge/vector/ingest",
                  #{domain => <<"pump_a1">>, source => <<"x">>, text => <<"x">>, format => <<"pdf">>}),
    {400, #{<<"error">> := <<"chunk_size must be a non-negative integer">>}} =
        request(post, "/api/knowledge/vector/ingest?domain=pump_a1&source=x&chunk_size=big",
                "text/plain", <<"x">>).

unknown_domain_404() ->
    {404, #{<<"error">> := <<"unknown domain">>}} =
        post_json("/api/knowledge/vector/search", #{domain => <<"nope_zz">>, query => <<"x">>}),
    {200, #{<<"domains">> := Domains}} = request(get, "/api/knowledge/vector/domains", "", <<>>),
    ?assertEqual([<<"pump_a1">>], Domains).

delete_source() ->
    {200, #{<<"chunks">> := 1}} = request(delete, "/api/knowledge/vector/pump_a1?source=network.md", "", <<>>),
    {200, #{<<"results">> := Rs}} =
        post_json("/api/knowledge/vector/search", #{domain => <<"pump_a1">>, query => <<"network">>, k => 10}),
    ?assertEqual([], [R || #{<<"metadata">> := #{<<"source">> := <<"network.md">>}} = R <- Rs]).

delete_by_id() ->
    {200, _} = post_json("/api/knowledge/vector/ingest",
                         #{domain => <<"valve_b2">>, source => <<"v.md">>, text => <<"# Valve\n\nIt opens at 3 bar.">>}),
    %% the chunk's id is v.md#0: in a URL its '#' is %23
    {200, #{<<"status">> := <<"deleted">>}} = request(delete, "/api/knowledge/vector/valve_b2/v.md%230", "", <<>>),
    {200, #{<<"results">> := Rs}} = post_json("/api/knowledge/vector/search", #{domain => <<"valve_b2">>, query => <<"opens">>, k => 5}),
    ?assertEqual([], Rs).

delete_domain() ->
    {200, _} = post_json("/api/knowledge/vector/ingest",
                         #{domain => <<"gone_c3">>, source => <<"g.md">>, text => <<"# Gone\n\nSoon.">>}),
    ok = vecstore:sync(vkb_gone_c3),
    File = filename:join(os:getenv("AGENTS_VECTORDB_DIR"), "vkb_gone_c3.vst"),
    ?assert(filelib:is_regular(File)),
    {400, _} = request(delete, "/api/knowledge/vector/gone_c3", "", <<>>),
    {200, #{<<"status">> := <<"deleted">>}} = request(delete, "/api/knowledge/vector/gone_c3?all=true", "", <<>>),
    ?assertNot(filelib:is_regular(File)),
    {200, #{<<"domains">> := Ds}} = request(get, "/api/knowledge/vector/domains", "", <<>>),
    ?assertNot(lists:member(<<"gone_c3">>, Ds)).

triples() ->
    {201, #{<<"id">> := Id}} = post_json("/api/knowledge/vector/plant_t1/triples",
                                         #{subject => <<"Pump P-7">>, predicate => <<"has seal kit">>, object => <<"SK-77">>}),
    {400, _} = post_json("/api/knowledge/vector/plant_t1/triples", #{subject => <<"x">>}),
    {200, #{<<"triples">> := [#{<<"id">> := Id, <<"object">> := <<"SK-77">>}]}} =
        request(get, "/api/knowledge/vector/plant_t1/triples", "", <<>>),
    {200, #{<<"triples">> := [_]}} = request(get, "/api/knowledge/vector/plant_t1/triples?entity=p-7", "", <<>>),
    {200, #{<<"triples">> := []}} = request(get, "/api/knowledge/vector/plant_t1/triples?entity=boiler", "", <<>>),
    {200, _} = request(delete, "/api/knowledge/vector/plant_t1/triples/" ++ binary_to_list(Id), "", <<>>),
    {200, #{<<"triples">> := []}} = request(get, "/api/knowledge/vector/plant_t1/triples", "", <<>>),
    %% extract an uploaded document again (the model mocked)
    {200, _} = post_json("/api/knowledge/vector/ingest", #{domain => <<"plant_t1">>, source => <<"v.md">>,
                                                        text => <<"# Valve\n\nValve V-9 opens at 5 bar.">>}),
    {202, #{<<"documents">> := 1}} = post_json("/api/knowledge/vector/plant_t1/triples/extract", #{}),
    wait_triples(50),
    {200, #{<<"triples">> := [#{<<"subject">> := <<"Valve V-9">>, <<"source">> := <<"v.md">>}]}} =
        request(get, "/api/knowledge/vector/plant_t1/triples", "", <<>>).

wait_triples(0) -> error(still_extracting);
wait_triples(N) -> case eagent_triples:pending() of 0 -> ok; _ -> timer:sleep(20), wait_triples(N - 1) end.

embeddings_503() ->
    os:putenv("EMBEDDINGS_BASE_URL", "https://8.8.8.8/v1"),
    try
        {503, #{<<"error">> := <<"embeddings endpoint is not local">>}} =
            post_json("/api/knowledge/vector/ingest",
                      #{domain => <<"pump_a1">>, source => <<"y.md">>, text => <<"secret">>})
    after
        os:putenv("EMBEDDINGS_BASE_URL", fake_embeddings_server:base_url())
    end.

%% -- helpers ----------------------------------------------------------------

post_json(Path, Body) ->
    request(post, Path, "application/json", jsx:encode(Body)).

request(Method, Path, ContentType, Body) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ Path,
    Req = case Method of
        get    -> {Url, []};
        delete -> {Url, []};
        post   -> {Url, [], ContentType, Body}
    end,
    {ok, {{_, Status, _}, _, Resp}} = httpc:request(Method, Req, [], [{body_format, binary}]),
    {Status, jsx:decode(Resp, [return_maps])}.
