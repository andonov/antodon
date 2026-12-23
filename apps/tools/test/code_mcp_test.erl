-module(code_mcp_test).
-include_lib("eunit/include/eunit.hrl").

%% The coding tools on a temporary git worktree: reading, searching, exact
%% edits, writes, the project's commands, and paths kept inside the root.

setup() ->
    Root = filename:join("/tmp", "code_mcp_test_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join([Root, "src", "x"])),
    ok = file:write_file(filename:join([Root, "src", "a.erl"]),
                         "-module(a).\n-export([f/0]).\n\nf() ->\n    ok.\n\ng() -> ok.\ng() -> ok.\n"),
    ok = filelib:ensure_dir(filename:join([Root, ".eagent", "x"])),
    ok = file:write_file(filename:join([Root, ".eagent", "commands.json"]),
                         <<"{\"ok\": \"echo all good\", \"fail\": \"echo 'src/a.erl:3: syntax error'; exit 2\","
                           " \"slow\": {\"cmd\": \"sleep 5\", \"timeout\": 1}}">>),
    "" = os:cmd("cd " ++ Root ++ " && git init -q && git add -A && git -c user.name=t -c user.email=t@t commit -qm init"),
    #{root => Root, commands => cmds(Root)}.

cmds(Root) ->
    %% load_commands is internal; read it the way main/1 does
    {ok, Bin} = file:read_file(filename:join([Root, ".eagent", "commands.json"])),
    maps:map(fun(_, #{<<"cmd">> := C, <<"timeout">> := T}) -> #{cmd => binary_to_list(C), timeout => T};
                (_, C) -> #{cmd => binary_to_list(C), timeout => 900} end, json:decode(Bin)).

cleanup(#{root := Root}) -> os:cmd("rm -rf " ++ Root).

text({ok, T}) -> unicode:characters_to_binary(T);
text({error, T}) -> unicode:characters_to_binary(T).

code_mcp_test_() ->
    {foreach, fun setup/0, fun cleanup/1,
     [fun(St) -> {"read", fun() -> read(St) end} end,
      fun(St) -> {"search and list", fun() -> search(St) end} end,
      fun(St) -> {"edit", fun() -> edit(St) end} end,
      fun(St) -> {"write", fun() -> write(St) end} end,
      fun(St) -> {"run", {timeout, 20, fun() -> run(St) end}} end,
      fun(St) -> {"confined", fun() -> confined(St) end} end,
      fun(St) -> {"protocol", fun() -> protocol(St) end} end,
      fun(St) -> {"escript over stdio", {timeout, 60, fun() -> escript(St) end}} end,
      fun(St) -> {"erlang tools", {timeout, 60, fun() -> erlang_tools(St) end}} end,
      fun(St) -> {"otp_doc", fun() -> otp_doc(St) end} end,
      fun(St) -> {"eval", {timeout, 60, fun() -> eval(St) end}} end,
      fun(St) -> {"history", fun() -> history(St) end} end,
      fun(St) -> {"os_doc, callers and test refuse what they can't do", fun() -> refusals(St) end} end]}.

%% What a call really returns, from a fresh node: the value, or the exception.
eval(St) ->
    T = text(code_mcp:call(<<"eval">>, #{<<"expression">> => <<"unicode:characters_to_binary(<<\"a\", 16#e9>>)">>}, St)),
    ?assertMatch({match, _}, re:run(T, "=> \\{incomplete,<<\"a\">>")),
    %% a value with invalid UTF-8 comes back as text, not as an error (round 3: 91 of 185 eval calls)
    %% with no locale, as in the card containers, erl prints such a value as raw Latin-1 bytes
    Saved = [{V, os:getenv(V)} || V <- ["LANG", "LC_ALL", "LC_CTYPE"]],
    [os:unsetenv(V) || {V, _} <- Saved],
    Res = (catch code_mcp:call(<<"eval">>, #{<<"expression">> => <<"unicode:characters_to_binary(<<\"a\", 16#e9>>).">>}, St)),
    [case X of false -> ok; _ -> os:putenv(V, X) end || {V, X} <- Saved],
    {ok, Raw} = Res,
    R = unicode:characters_to_binary(Raw),
    ?assert(is_binary(R)),
    ?assertMatch({match, _}, re:run(R, "incomplete")),
    ?assertEqual(<<"a\\xE9b">>, code_mcp:valid_utf8(<<"a", 16#e9, "b">>)),
    ?assertEqual(<<"é"/utf8>>, code_mcp:valid_utf8(<<"é"/utf8>>)),
    E = text(code_mcp:call(<<"eval">>, #{<<"expression">> => <<"X = 1, X + undefined.">>}, St)),
    ?assertMatch({match, _}, re:run(E, "\\*\\* error: badarith")).

history(St) ->
    L = text(code_mcp:call(<<"history">>, #{<<"path">> => <<"src/a.erl">>}, St)),
    ?assertMatch({match, _}, re:run(L, "t: init")),
    F = text(code_mcp:call(<<"history">>, #{<<"path">> => <<"src/a.erl">>, <<"function">> => <<"f">>}, St)),
    ?assertMatch({match, _}, re:run(F, "\\+f\\(\\) ->")),
    B = text(code_mcp:call(<<"history">>, #{<<"path">> => <<"src/a.erl">>, <<"start">> => 4, <<"end">> => 5}, St)),
    ?assertEqual(2, length(binary:matches(B, <<"(t ">>))).

refusals(St) ->
    ?assertMatch({match, _}, re:run(text(code_mcp:call(<<"os_doc">>, #{<<"topic">> => <<"process_groups">>}, St)),
                                    "kill -9 -- -PGID")),
    ?assertMatch({error, _}, catch code_mcp:call(<<"os_doc">>, #{<<"topic">> => <<"x; rm -rf /">>}, St)),
    ?assertMatch({error, _}, catch code_mcp:call(<<"callers">>, #{<<"module">> => <<"a">>, <<"function">> => <<"f">>}, St)),
    ?assertMatch({error, _}, catch code_mcp:call(<<"test">>, #{}, St)),
    ?assertMatch({error, _}, catch code_mcp:call(<<"test">>, #{<<"modules">> => <<"a; rm -rf /">>}, St)),
    %% eunit's failures, not the log's tail
    Out = <<"===> Performing EUnit tests...\n..F\nFailures:\n\n  1) a_test:f_test/0\n     Failure/Error: "
            "?assertEqual(1, a:f())\n       expected: 1\n            got: ok\n\nFinished in 0.1 seconds\n"
            "3 tests, 1 failures\n">>,
    R = iolist_to_binary(code_mcp:test_report(Out)),
    ?assertMatch({match, _}, re:run(R, "^3 tests, 1 failures")),
    ?assertMatch({match, _}, re:run(R, "got: ok")),
    ?assertEqual(nomatch, re:run(R, "Finished in")).

read(St) ->
    T = text(code_mcp:call(<<"read">>, #{<<"path">> => <<"src/a.erl">>, <<"start">> => 4, <<"lines">> => 2}, St)),
    ?assertMatch({match, _}, re:run(T, "lines 4-5 of 8")),
    ?assertMatch({match, _}, re:run(T, "4: f\\(\\) ->")),
    ?assertMatch({error, _}, code_mcp:call(<<"read">>, #{<<"path">> => <<"src/none.erl">>}, St)).

search(St) ->
    T = text(code_mcp:call(<<"search">>, #{<<"pattern">> => <<"^g\\(\\)">>}, St)),
    ?assertMatch({match, _}, re:run(T, "src/a.erl:7:g\\(\\) -> ok.")),
    ?assertEqual(<<"no match">>, text(code_mcp:call(<<"search">>, #{<<"pattern">> => <<"zzz">>}, St))),
    L = text(code_mcp:call(<<"list">>, #{}, St)),
    ?assertMatch({match, _}, re:run(L, "src/")),
    ?assertEqual(nomatch, re:run(L, "\\.git\\b")).

edit(St = #{root := Root}) ->
    %% once: replaced
    ?assertMatch({ok, _}, code_mcp:call(<<"edit">>, #{<<"path">> => <<"src/a.erl">>, <<"old">> => <<"    ok.\n">>,
                                                      <<"new">> => <<"    done.\n">>}, St)),
    {ok, B} = file:read_file(filename:join(Root, "src/a.erl")),
    ?assertMatch({match, _}, re:run(B, "    done.")),
    %% twice: refused, file unchanged
    {error, Twice} = code_mcp:call(<<"edit">>, #{<<"path">> => <<"src/a.erl">>, <<"old">> => <<"g() -> ok.">>,
                                                 <<"new">> => <<"x">>}, St),
    ?assertMatch({match, _}, re:run(unicode:characters_to_binary(Twice), "occurs 2 times")),
    {ok, B} = file:read_file(filename:join(Root, "src/a.erl")),
    %% not at all
    ?assertMatch({error, _}, code_mcp:call(<<"edit">>, #{<<"path">> => <<"src/a.erl">>, <<"old">> => <<"nope">>,
                                                         <<"new">> => <<"x">>}, St)),
    %% diff shows it
    D = text(code_mcp:call(<<"diff">>, #{}, St)),
    ?assertMatch({match, _}, re:run(D, "\\+    done.")).

write(St = #{root := Root}) ->
    ?assertMatch({ok, _}, code_mcp:call(<<"write">>, #{<<"path">> => <<"src/new/b.erl">>,
                                                       <<"content">> => <<"-module(b).\n">>}, St)),
    ?assert(filelib:is_file(filename:join(Root, "src/new/b.erl"))),
    ?assertMatch({error, _}, code_mcp:call(<<"write">>, #{<<"path">> => <<"src/a.erl">>, <<"content">> => <<"x">>}, St)),
    ?assertMatch({ok, _}, code_mcp:call(<<"write">>, #{<<"path">> => <<"src/a.erl">>, <<"content">> => <<"x">>,
                                                       <<"replace">> => true}, St)).

run(St) ->
    Ok = text(code_mcp:call(<<"run">>, #{<<"name">> => <<"ok">>}, St)),
    ?assertMatch({match, _}, re:run(Ok, "passed \\(exit 0\\)")),
    Fail = text(code_mcp:call(<<"run">>, #{<<"name">> => <<"fail">>}, St)),
    ?assertMatch({match, _}, re:run(Fail, "FAILED \\(exit 2\\)")),
    ?assertMatch({match, _}, re:run(Fail, "error lines:\\nsrc/a.erl:3: syntax error")),
    Slow = text(code_mcp:call(<<"run">>, #{<<"name">> => <<"slow">>}, St)),
    ?assertMatch({match, _}, re:run(Slow, "TIMED OUT")),
    ?assertMatch({error, _}, code_mcp:call(<<"run">>, #{<<"name">> => <<"rm">>}, St)).

confined(St = #{root := Root}) ->
    Out = fun(P) -> catch code_mcp:call(<<"read">>, #{<<"path">> => P}, St) end,
    ?assertMatch({error, _}, Out(<<"../etc/passwd">>)),
    ?assertMatch({error, _}, Out(<<"/etc/passwd">>)),
    ?assertMatch({error, _}, Out(<<"src/../../etc/passwd">>)),
    ok = file:make_symlink("/etc", filename:join(Root, "link")),
    ?assertMatch({error, _}, Out(<<"link/passwd">>)),
    ?assertMatch({error, _}, catch code_mcp:call(<<"write">>, #{<<"path">> => <<"link/x">>,
                                                               <<"content">> => <<"x">>}, St)).

protocol(St) ->
    Init = code_mcp:handle(#{<<"id">> => 1, <<"method">> => <<"initialize">>, <<"params">> => #{}}, St),
    ?assertMatch(#{<<"result">> := #{<<"serverInfo">> := #{<<"name">> := <<"eagent-code">>}}}, Init),
    #{<<"result">> := #{<<"tools">> := Tools}} =
        code_mcp:handle(#{<<"id">> => 2, <<"method">> => <<"tools/list">>}, St),
    Names = [maps:get(<<"name">>, T) || T <- Tools],
    ?assertEqual([<<"list">>, <<"read">>, <<"search">>, <<"diff">>, <<"edit">>, <<"write">>, <<"outline">>,
                  <<"read_function">>, <<"compile_module">>, <<"replace_function">>, <<"add_function">>,
                  <<"otp_doc">>, <<"test">>, <<"eval">>, <<"callers">>, <<"history">>, <<"os_doc">>, <<"run">>], Names),
    RO = [maps:get(<<"name">>, T) || T <- Tools, maps:get(<<"readOnlyHint">>, maps:get(<<"annotations">>, T))],
    ?assertEqual([<<"list">>, <<"read">>, <<"search">>, <<"diff">>, <<"outline">>, <<"read_function">>,
                  <<"compile_module">>, <<"otp_doc">>, <<"test">>, <<"eval">>, <<"callers">>, <<"history">>,
                  <<"os_doc">>], RO),
    #{<<"result">> := #{<<"isError">> := true}} =
        code_mcp:handle(#{<<"id">> => 3, <<"method">> => <<"tools/call">>,
                          <<"params">> => #{<<"name">> => <<"read">>, <<"arguments">> => #{}}}, St),
    ?assertEqual(none, code_mcp:handle(#{<<"method">> => <<"notifications/initialized">>}, St)),
    %% all of it encodes
    _ = json:encode(Init).

%% The built escript, driven over stdin/stdout as eagent's MCP client drives it.
escript(#{root := Root}) ->
    Out = filename:join(Root, "code_mcp.escript"),
    ok = code_mcp:build(Out),
    In = filename:join(Root, "in.jsonl"),
    ok = file:write_file(In, [<<"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}\n">>,
                              <<"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n">>,
                              <<"{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":"
                                "{\"name\":\"read\",\"arguments\":{\"path\":\"src/a.erl\",\"lines\":1}}}\n">>]),
    Lines = [L || L <- string:split(os:cmd("cd " ++ Root ++ " && timeout 30 " ++ Out ++ " < " ++ In), "\n", all), L =/= []],
    [Init, Read] = [json:decode(unicode:characters_to_binary(L)) || L <- Lines],
    ?assertMatch(#{<<"id">> := 1, <<"result">> := #{<<"serverInfo">> := _}}, Init),
    #{<<"id">> := 2, <<"result">> := #{<<"content">> := [#{<<"text">> := T}]}} = Read,
    ?assertMatch({match, _}, re:run(T, "1: -module\\(a\\).")).

-define(MOD, <<"-module(m).\n-behaviour(gen_server).\n-export([f/1, g/0]).\n-record(r, {a, b}).\n\n"
               "%% f: doubles a number,\n%% or says no.\n-spec f(integer()) -> integer() | no.\n"
               "f(X) when is_integer(X) ->\n    X * 2;\nf(_) ->\n    no.\n\n"
               "g() -> #r{a = 1}.\n">>).

%% outline, read_function, replace_function, compile_module on a real module.
erlang_tools(St = #{root := Root}) ->
    P = filename:join(Root, "src/m.erl"),
    ok = file:write_file(P, ?MOD),
    T = fun(R) -> unicode:characters_to_binary(element(2, R)) end,
    O = T(code_mcp:call(<<"outline">>, #{<<"path">> => <<"src/m.erl">>}, St)),
    ?assertMatch({match, _}, re:run(O, "module m")),
    ?assertMatch({match, _}, re:run(O, "behaviours: gen_server")),
    ?assertMatch({match, _}, re:run(O, "exports: f/1, g/0")),
    ?assertMatch({match, _}, re:run(O, "records: r")),
    ?assertMatch({match, _}, re:run(O, "f/1  lines 9-12 \\(spec\\)")),
    ?assertMatch({match, _}, re:run(O, "g/0  lines 14-14")),
    %% read: the comment, the spec, both clauses, nothing of g
    R = T(code_mcp:call(<<"read_function">>, #{<<"path">> => <<"src/m.erl">>, <<"name">> => <<"f">>}, St)),
    ?assertMatch({match, _}, re:run(R, "lines 6-12")),
    ?assertMatch({match, _}, re:run(R, "6: %% f: doubles")),
    ?assertMatch({match, _}, re:run(R, "8: -spec f")),
    ?assertMatch({match, _}, re:run(R, "12:     no.")),
    ?assertEqual(nomatch, re:run(R, "g\\(\\)")),
    %% absolute paths inside the worktree are taken
    ?assertMatch({ok, _}, code_mcp:call(<<"read_function">>, #{<<"path">> => list_to_binary(P), <<"name">> => <<"g">>}, St)),
    ?assertMatch({error, _}, code_mcp:call(<<"read_function">>, #{<<"path">> => <<"src/m.erl">>, <<"name">> => <<"h">>}, St)),
    %% replace: parsed first; a syntax error or another function changes nothing
    {ok, Before} = file:read_file(P),
    ?assertMatch({error, _}, code_mcp:call(<<"replace_function">>, #{<<"path">> => <<"src/m.erl">>, <<"name">> => <<"f">>,
                                                                   <<"new">> => <<"f(X) -> X *.">>}, St)),
    ?assertMatch({error, _}, code_mcp:call(<<"replace_function">>, #{<<"path">> => <<"src/m.erl">>, <<"name">> => <<"f">>,
                                                                   <<"new">> => <<"h(X) -> X.">>}, St)),
    {ok, Before} = file:read_file(P),
    New = <<"-spec f(number()) -> number().\nf(X) ->\n    X * 3.\n">>,
    Rep = T(code_mcp:call(<<"replace_function">>, #{<<"path">> => <<"src/m.erl">>, <<"name">> => <<"f">>, <<"new">> => New}, St)),
    ?assertMatch({match, _}, re:run(Rep, "replaced f/1")),
    ?assertMatch({match, _}, re:run(Rep, "compile: ok")),
    {ok, After} = file:read_file(P),
    ?assertMatch({match, _}, re:run(After, "%% f: doubles a number,\n%% or says no.\n-spec f\\(number\\(\\)\\)")),
    ?assertEqual(nomatch, re:run(After, "\n    no\\.")),       %% the old clause, not the comment
    ?assertMatch({match, _}, re:run(After, "g\\(\\) -> #r\\{a = 1\\}.")),
    %% the compiler's errors, with lines
    {ok, _} = code_mcp:call(<<"edit">>, #{<<"path">> => <<"src/m.erl">>, <<"old">> => <<"#r{a = 1}">>,
                                          <<"new">> => <<"#r{c = 1}">>}, St),
    C = T(code_mcp:call(<<"compile_module">>, #{<<"path">> => <<"src/m.erl">>}, St)),
    ?assertMatch({match, _}, re:run(C, "compile: FAILED")),
    ?assertMatch({match, _}, re:run(C, "src/m.erl:1[0-9]:[0-9]+: field c undefined in record r")),
    {ok, _} = code_mcp:call(<<"edit">>, #{<<"path">> => <<"src/m.erl">>, <<"old">> => <<"#r{c = 1}">>,
                                          <<"new">> => <<"#r{a = 1}">>}, St),
    %% add_function: after a named function, or at the end; parsed first; never a second f/1
    Add = fun(Args) -> code_mcp:call(<<"add_function">>, Args#{<<"path">> => <<"src/m.erl">>}, St) end,
    ?assertMatch({error, _}, Add(#{<<"new">> => <<"h(X) -> X +.">>})),
    ?assertMatch({error, _}, Add(#{<<"new">> => <<"f(X) -> X.">>})),
    ?assertMatch({error, _}, Add(#{<<"new">> => <<"h(X) -> X.">>, <<"after">> => <<"nope">>})),
    A1 = T(Add(#{<<"new">> => <<"%% h: the same\n-spec h(T) -> T.\nh(X) -> X.">>, <<"after">> => <<"f/1">>})),
    ?assertMatch({match, _}, re:run(A1, "added h/1")),
    ?assertMatch({match, _}, re:run(A1, "compile: ok")),          %% unused-function warnings allowed
    A2 = T(Add(#{<<"new">> => <<"k() -> ok.">>})),
    ?assertMatch({match, _}, re:run(A2, "added k/0")),
    {ok, Final} = file:read_file(P),
    ?assertMatch({match, _}, re:run(Final, "X \\* 3\\.\n\n%% h: the same\n-spec h\\(T\\) -> T\\.\nh\\(X\\) -> X\\.")),
    ?assertMatch({match, _}, re:run(Final, "k\\(\\) -> ok\\.\n?$")).

%% OTP's own documentation: a module's functions; a function's signature, spec and text.
otp_doc(St) ->
    T = fun(R) -> unicode:characters_to_binary(element(2, R)) end,
    M = T(code_mcp:call(<<"otp_doc">>, #{<<"module">> => <<"lists">>}, St)),
    ?assertMatch({match, _}, re:run(M, "module lists")),
    ?assertMatch({match, _}, re:run(M, "keyfind/3")),
    F = T(code_mcp:call(<<"otp_doc">>, #{<<"module">> => <<"unicode">>, <<"function">> => <<"characters_to_binary">>,
                                         <<"arity">> => 2}, St)),
    ?assertMatch({match, _}, re:run(F, "== unicode:characters_to_binary/2")),
    ?assertMatch({match, _}, re:run(F, "-spec characters_to_binary\\(Data, InEncoding\\)")),
    ?assertMatch({match, _}, re:run(F, "\\{error, binary\\(\\), RestData\\}")),
    ?assertEqual(nomatch, re:run(F, "characters_to_binary/3")),
    ?assertMatch({error, _}, code_mcp:call(<<"otp_doc">>, #{<<"module">> => <<"no_such_module_x">>}, St)),
    ?assertMatch({error, _}, catch code_mcp:call(<<"otp_doc">>, #{<<"module">> => <<"../etc">>}, St)),
    ?assertMatch({ok, _}, code_mcp:call(<<"otp_doc">>, #{<<"module">> => <<"lists">>, <<"function">> => <<"nope">>}, St)).
