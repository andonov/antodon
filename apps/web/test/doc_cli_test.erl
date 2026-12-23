%%% doc_cli_test.erl — tools/cli/eagent-doc, the terminal's document commands,
%%% run as a person runs them, against the documents API over HTTP (/api/v1,
%%% through eagent_api_v1, on eagent_router's knowledge routes). This module
%%% also answers GET /api/profiles/:id, for -i: an instance's docs_domain.
-module(doc_cli_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2]).

-define(L, doc_cli_test_listener).

cli_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     %% each test runs eagent-doc (an escript) several times: on a loaded machine (CI's
     %% runner shares its host) that passes eunit's 5 s default
     fun(Dir) -> {inorder, [{D, {timeout, 60, F}} || {D, F} <- [
        {"new from a file, typed, list, show", fun new_list_show/0},
        {"search", fun search/0},
        {"section, replace, append, tag; versions, restore", fun edits/0},
        {"edit in $EDITOR", fun() -> edit(Dir) end},
        {"edit refused when the document changed meanwhile; the text is kept", fun() -> edit_conflict(Dir) end},
        {"upload a Word file, then a new version of it", fun() -> upload(Dir) end},
        {"-i: the instance's documentation domain", fun by_instance/0},
        {"errors: exit 1 with the API's message, 2 for usage", fun errors/0}
     ]]} end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/doc_cli_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join([Dir, "docs", "x"])),
    os:putenv("AGENTS_VECTORDB_DIR", Dir),
    os:putenv("AGENTS_DOCS_DIR", filename:join(Dir, "docs")),
    application:load(vecstore),
    {ok, _} = application:ensure_all_started(vecstore),
    os:unsetenv("EMBEDDINGS_BASE_URL"),                         %% words only, as with no embeddings server
    {ok, Vks} = vector_knowledge_store:start_link(), unlink(Vks),
    {ok, Docs} = eagent_docs:start_link(), unlink(Docs),
    {ok, _} = application:ensure_all_started(cowboy),
    Routes = [R || {Path, _, _} = R <- eagent_router:routes(), lists:prefix("/api/knowledge/", Path)] ++
             [{"/api/profiles/:id", ?MODULE, []}],
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', Routes}])},
                                   middlewares => [eagent_api_v1, cowboy_router, cowboy_handler]}),
    Dir.

cleanup(Dir) ->
    cowboy:stop_listener(?L),
    catch gen_server:stop(eagent_docs),
    catch gen_server:stop(vector_knowledge_store),
    application:stop(vecstore),
    [os:unsetenv(V) || V <- ["AGENTS_VECTORDB_DIR", "AGENTS_DOCS_DIR"]],
    file:del_dir_r(Dir).

%% GET /api/profiles/:id: pump-c3's documentation is in the domain pump_c3
init(Req, State) ->
    Body = #{<<"profile">> => #{<<"id">> => cowboy_req:binding(id, Req), <<"docs_domain">> => <<"pump_c3">>}},
    {ok, cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req), State}.

new_list_show() ->
    File = filename:join(scratch(), "c3-manual.md"),
    ok = file:write_file(File, <<"# C3 manual\n\n## Seals\n\nReplace them yearly.\n\n## Bearings\n\nGrease every 500 hours.\n">>),
    {0, Out} = cli("new 'C3 manual' " ++ File),
    ?assert(has(Out, "created c3-manual.md, version 1")),
    {0, Typed} = cli("new 'Shift notes'", "Valve V2 sticks when cold.\n.\nnot this line\n"),
    ?assert(has(Typed, "created shift-notes.md")),
    {0, List} = cli("list"),
    ?assert(has(List, "c3-manual.md")),
    ?assert(has(List, "shift-notes.md")),
    {0, Notes} = cli("show shift-notes.md"),
    ?assert(has(Notes, "Valve V2 sticks when cold.")),
    ?assertNot(has(Notes, "not this line")),
    {0, Sec} = cli("show c3-manual.md -s Bearings"),
    ?assert(has(Sec, "Grease every 500 hours.")),
    ?assertNot(has(Sec, "yearly")).

search() ->
    {0, Out} = cli("search grease bearings"),
    ?assert(has(Out, "c3-manual.md § Bearings")),
    {0, None} = cli("search zeppelin"),
    ?assert(has(None, "(nothing found)")).

edits() ->
    {0, _} = cli("section c3-manual.md Seals -m 'new interval'", "Replace them every 2 years.\n"),
    {0, _} = cli("replace c3-manual.md '500 hours' '400 hours'"),
    {0, _} = cli("append c3-manual.md 'Check for noise.' -s Bearings"),
    {0, Tag} = cli("tag c3-manual.md manual,c3"),
    ?assert(has(Tag, "version 5")),
    {0, Text} = cli("show c3-manual.md"),
    [?assert(has(Text, S)) || S <- ["every 2 years", "400 hours", "Check for noise."]],
    {0, Vs} = cli("versions c3-manual.md"),
    ?assert(has(Vs, "new interval")),
    {0, _} = cli("restore c3-manual.md 1"),
    {0, Back} = cli("show c3-manual.md"),
    ?assert(has(Back, "500 hours")),
    {0, Old} = cli("show c3-manual.md -v 3"),
    ?assert(has(Old, "400 hours")).

edit(Dir) ->
    Ed = editor(Dir, "sed -i 's/sticks/sticks below 5 °C/' \"$1\""),
    {0, Out} = cli("edit shift-notes.md -m 'more precise'", "", "EDITOR=" ++ Ed),
    ?assert(has(Out, "saved shift-notes.md, version 2")),
    {0, Text} = cli("show shift-notes.md"),
    ?assert(has(Text, "below 5 °C")),
    {0, NoChange} = cli("edit shift-notes.md", "", "EDITOR=true"),
    ?assert(has(NoChange, "no change")).

edit_conflict(Dir) ->
    %% while "the editor" is open, someone else saves a new version
    Ed = editor(Dir, cmd_line("tag shift-notes.md busy") ++ " >/dev/null; echo 'my rewrite' > \"$1\""),
    {1, Out} = cli("edit shift-notes.md", "", "EDITOR=" ++ Ed),
    ?assert(has(Out, "changed while you edited it (now version 3)")),
    %% the person's text is kept, in the file named
    [_, Rest] = string:split(Out, "your text is in "),
    Kept = hd(string:lexemes(Rest, "\n")),
    ?assertEqual({ok, <<"my rewrite\n">>}, file:read_file(Kept)),
    {0, Text} = cli("show shift-notes.md"),
    ?assertNot(has(Text, "my rewrite")).

upload(Dir) ->
    Docx = fun(T) ->
               Xml = <<"<w:document><w:body><w:p><w:r><w:t>", T/binary, "</w:t></w:r></w:p></w:body></w:document>">>,
               {ok, {_, Zip}} = zip:create("x.docx", [{"word/document.xml", Xml}], [memory]),
               Zip
           end,
    File = filename:join(Dir, "Spare parts.docx"),
    ok = file:write_file(File, Docx(<<"Seal kit SK-2">>)),
    {0, Out} = cli("upload '" ++ File ++ "'"),
    ?assert(has(Out, "created spare-parts.md, version 1")),
    ok = file:write_file(File, Docx(<<"Seal kit SK-3">>)),
    {0, Out2} = cli("upload '" ++ File ++ "' spare-parts.md"),
    ?assert(has(Out2, "saved spare-parts.md, version 2")),
    {0, Text} = cli("show spare-parts.md"),
    ?assert(has(Text, "SK-3")).

by_instance() ->
    {0, Out} = run("-i pump-c3 list", "", ""),
    ?assert(has(Out, "c3-manual.md")).

errors() ->
    {1, Missing} = cli("show nothing.md"),
    ?assert(has(Missing, "HTTP 404 no such document")),
    {1, Twice} = cli("replace c3-manual.md e x"),
    ?assert(has(Twice, "occurs")),
    {2, _} = cli("frobnicate"),
    {2, _} = cli("show"),
    {2, _} = run("list", "", "EAGENT_INSTANCE=").

%% -- running it ------------------------------------------------------------------------------

cli(Args) -> cli(Args, "").
cli(Args, Stdin) -> cli(Args, Stdin, "").
cli(Args, Stdin, Env) -> run("-d pump_c3 " ++ Args, Stdin, Env).

run(Args, Stdin, Env) ->
    In = filename:join(scratch(), "doc_cli_stdin"),
    ok = file:write_file(In, Stdin),
    Out = os:cmd(lists:flatten([env(), " ", Env, " ", script(), " ", Args, " < ", In, " 2>&1; echo \"<exit $?>\""])),
    {match, [Code]} = re:run(Out, "<exit (\\d+)>", [{capture, all_but_first, list}, unicode]),
    {list_to_integer(Code), Out}.

has(Out, S) -> string:find(Out, S) =/= nomatch.

cmd_line(Args) -> lists:flatten([env(), " ", script(), " -d pump_c3 ", Args]).

env() ->
    lists:flatten(io_lib:format("HOME=~s EAGENT_URL=http://127.0.0.1:~b EAGENT_TOKEN_FILE=/nonexistent EAGENT_TOKEN=t "
                                "NO_COLOR=1 TMPDIR=~s",
                                [scratch(), ranch:get_port(?L), scratch()])).

script() -> filename:join(element(2, file:get_cwd()), "tools/cli/eagent-doc").

%% an "editor": a script given the file to edit as $1
editor(Dir, Body) ->
    F = filename:join(Dir, "editor-" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".sh"),
    ok = file:write_file(F, unicode:characters_to_binary(["#!/bin/sh\n", Body, "\n"])),
    ok = file:change_mode(F, 8#755),
    F.

scratch() -> filename:join(element(2, file:get_cwd()), "_build/test").
