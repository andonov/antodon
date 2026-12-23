%%% documents_handler_test.erl — /api/knowledge/vector/:domain/docs/* over
%%% real HTTP, on eagent_router's knowledge routes in their order (the docs
%%% routes before :domain/:id).
-module(documents_handler_test).
-include_lib("eunit/include/eunit.hrl").

-define(L, documents_handler_test_listener).
-define(P, "/api/knowledge/vector/pump_b2/docs").

http_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [
        {"create, read as JSON and raw",               fun create_read/0},
        {"PATCH a section; a stale base_version is 409", fun patch_conflict/0},
        {"search and list",                            fun search_list/0},
        {"a PDF uploaded as a document",               fun upload_pdf/0},
        {"versions, restore, delete",                  fun versions_restore_delete/0},
        {"bad domain, bad id, bad edit",               fun errors/0}
     ] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/docs_http_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join([Dir, "docs", "x"])),
    os:putenv("AGENTS_VECTORDB_DIR", Dir),
    os:putenv("AGENTS_DOCS_DIR", filename:join(Dir, "docs")),
    application:load(vecstore),
    {ok, _} = application:ensure_all_started(vecstore),
    ok = fake_embeddings_server:start(),
    os:putenv("EMBEDDINGS_BASE_URL", fake_embeddings_server:base_url()),
    os:putenv("EMBEDDINGS_MODEL", "test-embed"),
    {ok, Vks} = vector_knowledge_store:start_link(), unlink(Vks),
    {ok, Docs} = eagent_docs:start_link(), unlink(Docs),
    Routes = [R || {Path, _, _} = R <- eagent_router:routes(), lists:prefix("/api/knowledge/", Path)],
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', Routes}])}}),
    Dir.

cleanup(Dir) ->
    cowboy:stop_listener(?L),
    catch gen_server:stop(eagent_docs),
    catch gen_server:stop(vector_knowledge_store),
    fake_embeddings_server:stop(),
    application:stop(vecstore),
    [os:unsetenv(V) || V <- ["AGENTS_VECTORDB_DIR", "AGENTS_DOCS_DIR", "EMBEDDINGS_BASE_URL", "EMBEDDINGS_MODEL"]],
    file:del_dir_r(Dir).

-define(TEXT, <<"# B2 pump\n\n## Pressure\n\nMax pressure 6 bar.\n\n## Firmware\n\nHold the button 5 s to reset.\n">>).

create_read() ->
    {201, #{<<"id">> := <<"b2-pump.md">>, <<"version">> := 1}} =
        json(post, ?P, #{title => <<"B2 pump">>, text => ?TEXT, tags => [<<"manual">>], by => <<"anna">>}),
    {200, #{<<"text">> := ?TEXT, <<"sections">> := [<<"B2 pump">>, <<"Pressure">>, <<"Firmware">>],
            <<"created_by">> := <<"anna">>}} = json(get, ?P "/b2-pump.md", undefined),
    {200, Raw, Headers} = raw(get, ?P "/b2-pump.md?raw=true&section=Firmware", undefined, undefined),
    ?assertEqual(<<"## Firmware\n\nHold the button 5 s to reset.\n">>, Raw),
    ?assertEqual("\"v1\"", proplists:get_value("etag", Headers)),
    {409, _} = json(post, ?P, #{id => <<"b2-pump.md">>, title => <<"again">>}).

patch_conflict() ->
    {200, #{<<"version">> := 2}} =
        json(patch, ?P "/b2-pump.md", #{op => <<"section">>, section => <<"Pressure">>, text => <<"Max pressure 7 bar.">>,
                                        base_version => 1, note => <<"new rating">>}),
    {409, #{<<"current_version">> := 2}} =
        json(patch, ?P "/b2-pump.md", #{op => <<"append">>, text => <<"x">>, base_version => 1}),
    {200, #{<<"text">> := T}} = json(get, ?P "/b2-pump.md", undefined),
    ?assertMatch({_, _}, binary:match(T, <<"7 bar">>)).

search_list() ->
    {200, #{<<"results">> := [#{<<"id">> := <<"b2-pump.md">>, <<"section">> := <<"Firmware">>} | _]}} =
        json(get, ?P "?q=reset%20button", undefined),
    {200, #{<<"documents">> := [#{<<"id">> := <<"b2-pump.md">>} = D]}} = json(get, ?P "?tag=manual", undefined),
    ?assertNot(maps:is_key(<<"versions">>, D)),
    {200, #{<<"count">> := 0}} = json(get, ?P "?tag=none", undefined).

upload_pdf() ->
    Content = <<"BT (Impeller clearance 0.3 mm.) Tj ET">>,
    Pdf = iolist_to_binary([<<"%PDF-1.4\n4 0 obj\n<< /Length ">>, integer_to_binary(byte_size(Content)),
                            <<" >>\nstream\n">>, Content, <<"\nendstream\nendobj\n%%EOF\n">>]),
    {201, #{<<"id">> := <<"clearances.txt">>, <<"format">> := <<"text">>}} =
        json_resp(raw(post, ?P "?name=Clearances.pdf", "application/pdf", Pdf)),
    {200, #{<<"text">> := <<"Impeller clearance 0.3 mm.">>}} = json(get, ?P "/clearances.txt", undefined).

versions_restore_delete() ->
    {200, #{<<"versions">> := [#{<<"version">> := 2, <<"note">> := <<"new rating">>}, #{<<"version">> := 1}]}} =
        json(get, ?P "/b2-pump.md/versions", undefined),
    {200, #{<<"text">> := ?TEXT}} = json(get, ?P "/b2-pump.md/versions/1", undefined),
    {200, #{<<"version">> := 3}} = json(post, ?P "/b2-pump.md/restore", #{version => 1}),
    {200, #{<<"text">> := ?TEXT}} = json(get, ?P "/b2-pump.md", undefined),
    {200, _} = json(delete, ?P "/b2-pump.md", undefined),
    {404, _} = json(get, ?P "/b2-pump.md", undefined).

errors() ->
    {404, _} = json(get, "/api/knowledge/vector/Bad%20Domain/docs", undefined),
    {400, _} = json(post, ?P, #{id => <<"../x">>, title => <<"x">>}),
    {400, _} = json(post, ?P, #{text => <<"no title">>}),
    {201, _} = json(post, ?P, #{id => <<"e.md">>, title => <<"E">>, text => <<"a a">>}),
    {400, #{<<"error">> := <<"the text to find occurs 2 times", _/binary>>}} =
        json(patch, ?P "/e.md", #{op => <<"find_replace">>, find => <<"a">>, replace => <<"b">>}),
    {400, _} = json(patch, ?P "/e.md", #{}).

json(Method, Path, undefined) -> json_resp(raw(Method, Path, undefined, undefined));
json(Method, Path, Body) -> json_resp(raw(Method, Path, "application/json", jsx:encode(Body))).

json_resp({Status, Body, _}) -> {Status, jsx:decode(Body, [return_maps])}.

raw(Method, Path, ContentType, Body) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ Path,
    Req = case Body of
        undefined -> {Url, []};
        _ -> {Url, [], ContentType, Body}
    end,
    {ok, {{_, Status, _}, Headers, Resp}} = httpc:request(Method, Req, [], [{body_format, binary}]),
    {Status, Resp, Headers}.
