%% code_mcp.erl
%% Coding tools for an eagent instance, as an MCP server over stdio.
%%
%%     code_mcp [--root DIR] [--commands FILE]
%%
%% Built into one self-contained escript (code_mcp:build/1, `make code-mcp`)
%% that needs only OTP 27: it runs inside a card's sandbox container, its
%% working directory the card's worktree, and gives the instance's model the
%% tools to change code there:
%%
%%   list      a directory                                  (reads)
%%   read      lines of a file, at most ?MAX_LINES          (reads)
%%   search    a regular expression in the tree (git grep)  (reads)
%%   diff      the worktree's changes (git diff)            (reads)
%%   edit      replace an exact text that occurs once       (writes)
%%   write     a new file, or a whole file replaced         (writes)
%%   run       one of the project's commands, by name       (runs)
%%   test      eunit for modules, or one test: the failures with expected/got
%%   eval      an Erlang expression with the project's compiled code
%%   callers   who calls a function (xref over the project's apps)
%%   history   a file's or a function's commits, or who wrote which lines
%%   os_doc    a man page, or notes on process groups, signals, ports
%%
%% Every path is relative to the root and stays inside it (no "..", no
%% symlink out). `run` runs only the commands named in the commands file
%% (JSON: {"build": "rebar3 compile", "test": "rebar3 eunit", ...}; default
%% .eagent/commands.json under the root), each with its own timeout, and
%% answers with what matters: the exit status and the output's error lines
%% and tail, not the whole log.
%%
%% Writes are not marked read-only (readOnlyHint false): eagent runs them
%% only for an instance whose profile allows writes ("mcp_writes").
-module(code_mcp).

-export([main/1, build/1]).
-export([handle/2, call/3, test_report/1, valid_utf8/1]).   %% for tests

-include_lib("kernel/include/file.hrl").

-define(MAX_LINES, 400).
-define(MAX_TEXT, 24000).
-define(MAX_MATCHES, 200).
-define(TEST_TIMEOUT_S, 900).
-define(EVAL_TIMEOUT_S, 30).
-define(RUN_TIMEOUT_S, 900).
-define(OUT_TAIL, 60).

%% ---------------------------------------------------------------- server

main(Args) ->
    St = opts(Args, #{root => cwd(), commands => undefined}),
    Root = norm(maps:get(root, St)),
    Cmds = load_commands(maps:get(commands, St), Root),
    ok = io:setopts(standard_io, [binary, {encoding, utf8}]),
    loop(#{root => Root, commands => Cmds}).

opts(["--root", D | T], St) -> opts(T, St#{root => D});
opts(["--commands", F | T], St) -> opts(T, St#{commands => F});
opts([_ | T], St) -> opts(T, St);
opts([], St) -> St.

cwd() -> {ok, D} = file:get_cwd(), D.

loop(St) ->
    case io:get_line(standard_io, "") of
        eof -> ok;
        {error, _} -> ok;
        Line ->
            case catch json:decode(string:trim(Line)) of
                #{} = Msg ->
                    case handle(Msg, St) of
                        none -> ok;
                        Reply -> io:put_chars(standard_io, [json:encode(Reply), $\n])
                    end;
                _ -> ok
            end,
            loop(St)
    end.

%% One JSON-RPC message -> its reply, or none for a notification.
handle(#{<<"id">> := Id} = M, St) ->
    Method = maps:get(<<"method">>, M, <<>>),
    Params = maps:get(<<"params">>, M, #{}),
    case Method of
        <<"initialize">> ->
            ok(Id, #{<<"protocolVersion">> => maps:get(<<"protocolVersion">>, Params, <<"2024-11-05">>),
                     <<"capabilities">> => #{<<"tools">> => #{}},
                     <<"serverInfo">> => #{<<"name">> => <<"eagent-code">>, <<"version">> => <<"1">>}});
        <<"tools/list">> ->
            ok(Id, #{<<"tools">> => tools(St)});
        <<"tools/call">> ->
            Name = maps:get(<<"name">>, Params, <<>>),
            Args = maps:get(<<"arguments">>, Params, #{}),
            case catch call(Name, Args, St) of
                {ok, Text} -> ok(Id, #{<<"content">> => [text(Text)]});
                {error, Why} -> ok(Id, #{<<"content">> => [text(Why)], <<"isError">> => true});
                {'EXIT', Crash} ->
                    ok(Id, #{<<"content">> => [text(io_lib:format("error: ~0p", [Crash]))], <<"isError">> => true})
            end;
        <<"ping">> -> ok(Id, #{});
        _ -> #{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id,
               <<"error">> => #{<<"code">> => -32601, <<"message">> => <<"unknown method">>}}
    end;
handle(_Notification, _St) ->
    none.

ok(Id, Result) -> #{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id, <<"result">> => Result}.
text(T) -> #{<<"type">> => <<"text">>, <<"text">> => unicode:characters_to_binary(T)}.

%% ---------------------------------------------------------------- tools

tools(#{commands := Cmds}) ->
    Str = #{<<"type">> => <<"string">>},
    Int = #{<<"type">> => <<"integer">>},
    RO = #{<<"readOnlyHint">> => true},
    RW = #{<<"readOnlyHint">> => false},
    T = fun(Name, Desc, Props, Req, Ann) ->
                #{<<"name">> => Name, <<"description">> => Desc, <<"annotations">> => Ann,
                  <<"inputSchema">> => #{<<"type">> => <<"object">>, <<"properties">> => Props,
                                         <<"required">> => Req}}
        end,
    Names = lists:sort(maps:keys(Cmds)),
    [T(<<"list">>, <<"List a directory of the worktree (path relative to it; \"\" is the root).">>,
       #{<<"path">> => Str}, [], RO),
     T(<<"read">>, <<"Read lines of a file: start (1-based, default 1) and lines (default and at most 400). "
                     "The answer says the file's length.">>,
       #{<<"path">> => Str, <<"start">> => Int, <<"lines">> => Int}, [<<"path">>], RO),
     T(<<"search">>, <<"Search the worktree for a regular expression (extended), optionally under a path: "
                       "file:line:text, at most 200 matches.">>,
       #{<<"pattern">> => Str, <<"path">> => Str}, [<<"pattern">>], RO),
     T(<<"diff">>, <<"The worktree's uncommitted changes (git diff), optionally of one path.">>,
       #{<<"path">> => Str}, [], RO),
     T(<<"edit">>, <<"Replace old with new in a file. old must occur exactly once (include enough "
                     "surrounding lines to make it unique); copy it exactly from read, without line numbers.">>,
       #{<<"path">> => Str, <<"old">> => Str, <<"new">> => Str}, [<<"path">>, <<"old">>, <<"new">>], RW),
     T(<<"write">>, <<"Write a whole file: a new one, or an existing one replaced when replace is true.">>,
       #{<<"path">> => Str, <<"content">> => Str, <<"replace">> => #{<<"type">> => <<"boolean">>}},
       [<<"path">>, <<"content">>], RW),
     T(<<"outline">>, <<"An Erlang module at a glance: its exports, records, behaviours, and every function "
                        "with its arity and lines. Use it before read on a large .erl file.">>,
       #{<<"path">> => Str}, [<<"path">>], RO),
     T(<<"read_function">>, <<"Read one Erlang function by name (every clause), with its -spec and the "
                              "comment above it, and line numbers. arity is needed only when the module has "
                              "several functions of that name.">>,
       #{<<"path">> => Str, <<"name">> => Str, <<"arity">> => Int}, [<<"path">>, <<"name">>], RO),
     T(<<"compile_module">>, <<"Compile one Erlang module (in memory, with the project's include paths): "
                               "its errors and warnings with line numbers, in about a second.">>,
       #{<<"path">> => Str}, [<<"path">>], RO),
     T(<<"replace_function">>, <<"Replace one Erlang function (all its clauses, and its -spec if it has "
                                 "one) with new text: the function's whole new source, its -spec first if it "
                                 "should keep one; helper functions may follow it. The comment above the "
                                 "function stays. The text is parsed first (a syntax error changes nothing), "
                                 "then the module is compiled and the compiler's answer returned.">>,
       #{<<"path">> => Str, <<"name">> => Str, <<"arity">> => Int, <<"new">> => Str},
       [<<"path">>, <<"name">>, <<"new">>], RW),
     T(<<"add_function">>, <<"Add a new Erlang function to a module: its whole source (its -spec first if "
                             "it has one, a %% comment above it if you like), inserted after the function named "
                             "in after (name, or name/arity), else at the end. The text is parsed first; then the "
                             "module is compiled and the compiler's answer returned. Export it with edit if it must "
                             "be exported.">>,
       #{<<"path">> => Str, <<"new">> => Str, <<"after">> => Str}, [<<"path">>, <<"new">>], RW),
     T(<<"otp_doc">>, <<"Look up Erlang/OTP's own documentation, before using a library function you are not "
                        "sure of: with a module only, its summary and exported functions; with a function (and "
                        "arity), its signature, -spec and documentation. E.g. module unicode, function "
                        "characters_to_binary.">>,
       #{<<"module">> => Str, <<"function">> => Str, <<"arity">> => Int}, [<<"module">>], RO),
     T(<<"test">>, <<"Run the project's eunit tests for modules (e.g. \"eagent_jobs_test\", several separated by "
                     "commas), or one test (\"eagent_jobs_test:cancel_test\"). Answers with the counts and each "
                     "failure: the test, the assertion, expected and got. Run it after every fix.">>,
       #{<<"modules">> => Str, <<"test">> => Str}, [], RO),
     T(<<"eval">>, <<"Evaluate Erlang expressions with the project's compiled code and OTP (compile first if you "
                     "changed something), e.g. \"unicode:characters_to_binary(<<16#e9>>).\" Use it to find out what "
                     "a library call really returns before relying on it. Answers with the value, what it printed, "
                     "or the exception; at most 30 s.">>,
       #{<<"expression">> => Str}, [<<"expression">>], RO),
     T(<<"callers">>, <<"Who calls a function: every function in the project's applications that calls "
                        "module:function (of any arity, or of the given one), from the compiler's cross reference "
                        "(compile first). Use it before changing a function's arguments or return value.">>,
       #{<<"module">> => Str, <<"function">> => Str, <<"arity">> => Int}, [<<"module">>, <<"function">>], RO),
     T(<<"history">>, <<"A file's history: its last commits (n, default 10); with function, the commits that "
                        "changed that function, with their diffs; with start and end, who changed those lines "
                        "last (git blame). Use it to see how similar changes were made.">>,
       #{<<"path">> => Str, <<"function">> => Str, <<"n">> => Int, <<"start">> => Int, <<"end">> => Int},
       [<<"path">>], RO),
     T(<<"os_doc">>, <<"Operating-system behaviour an Erlang program meets: a man page (e.g. \"setsid\", "
                       "\"kill\", \"2 setpgid\") when installed, else notes on: process_groups, signals, "
                       "ports_and_timeouts.">>,
       #{<<"topic">> => Str}, [<<"topic">>], RO),
     T(<<"run">>, iolist_to_binary(["Run one of the project's commands by name: ",
                                     lists:join(", ", Names), ". Answers with the exit status, the error "
                                     "lines and the end of the output."]),
       #{<<"name">> => #{<<"type">> => <<"string">>, <<"enum">> => Names}}, [<<"name">>], RW)].

call(<<"list">>, A, St) ->
    P = path(maps:get(<<"path">>, A, <<>>), St),
    case file:list_dir(P) of
        {ok, Names} ->
            L = [[N, case filelib:is_dir(filename:join(P, N)) of true -> "/"; false -> "" end]
                 || N <- lists:sort(Names), N =/= ".git"],
            {ok, lists:join("\n", L)};
        {error, Why} -> {error, io_lib:format("cannot list: ~p", [Why])}
    end;

call(<<"read">>, A, St) ->
    P = path(req(<<"path">>, A), St),
    Start = max(1, int(maps:get(<<"start">>, A, 1))),
    N = min(max(1, int(maps:get(<<"lines">>, A, ?MAX_LINES))), ?MAX_LINES),
    case file:read_file(P) of
        {ok, Bin} ->
            Lines = binary:split(Bin, <<"\n">>, [global]),
            Total = length(Lines) - case lists:last(Lines) of <<>> -> 1; _ -> 0 end,
            Part = lists:sublist(Lines, Start, N),
            End = Start + length(Part) - 1,
            Head = io_lib:format("~ts (lines ~b-~b of ~b)~n", [req(<<"path">>, A), Start, max(Start, End), Total]),
            Body = [[integer_to_list(Start + I - 1), ": ", L, "\n"] || {I, L} <- lists:enumerate(Part)],
            {ok, clip([Head | Body])};
        {error, Why} -> {error, io_lib:format("cannot read: ~p", [Why])}
    end;

call(<<"search">>, A, St = #{root := Root}) ->
    Pat = req(<<"pattern">>, A),
    Under = case maps:get(<<"path">>, A, <<>>) of
                <<>> -> [];
                Rel -> _ = path(Rel, St), ["--", binary_to_list(Rel)]
            end,
    {_, Out} = exec(["git", "-C", Root, "grep", "-n", "-I", "-E", "--max-count=50", "-e", binary_to_list(Pat)] ++ Under,
                    Root, 60),
    Lines = [L || L <- binary:split(Out, <<"\n">>, [global]), L =/= <<>>],
    case Lines of
        [] -> {ok, "no match"};
        _ ->
            More = length(Lines) - ?MAX_MATCHES,
            {ok, clip([lists:join("\n", lists:sublist(Lines, ?MAX_MATCHES)),
                       if More > 0 -> io_lib:format("~n... (~b more)", [More]); true -> "" end])}
    end;

call(<<"diff">>, A, St = #{root := Root}) ->
    Under = case maps:get(<<"path">>, A, <<>>) of
                <<>> -> [];
                Rel -> _ = path(Rel, St), ["--", binary_to_list(Rel)]
            end,
    {_, Stat} = exec(["git", "-C", Root, "status", "--short"] ++ Under, Root, 60),
    {_, Patch} = exec(["git", "-C", Root, "diff"] ++ Under, Root, 60),
    {ok, clip([<<"status:\n">>, Stat, <<"\n">>, Patch])};

call(<<"edit">>, A, St) ->
    Rel = req(<<"path">>, A),
    P = path(Rel, St),
    Old = req(<<"old">>, A),
    New = req(<<"new">>, A),
    case file:read_file(P) of
        {ok, Bin} ->
            case binary:matches(Bin, Old) of
                [] when Old =:= <<>> -> {error, "old is empty: to write a whole file, use write"};
                [] -> {error, "old does not occur in " ++ binary_to_list(Rel) ++
                              ": read the lines again and copy them exactly (no line numbers)"};
                [{Pos, Len}] ->
                    <<Before:Pos/binary, _:Len/binary, After/binary>> = Bin,
                    ok = file:write_file(P, [Before, New, After]),
                    Line = length(binary:matches(Before, <<"\n">>)) + 1,
                    {ok, io_lib:format("edited ~ts at line ~b (~b lines replaced by ~b)",
                                       [Rel, Line, lines(Old), lines(New)])};
                Many -> {error, io_lib:format("old occurs ~b times in ~ts: include more surrounding lines",
                                              [length(Many), Rel])}
            end;
        {error, Why} -> {error, io_lib:format("cannot read: ~p", [Why])}
    end;

call(<<"write">>, A, St) ->
    Rel = req(<<"path">>, A),
    P = path(Rel, St),
    Replace = maps:get(<<"replace">>, A, false) =:= true,
    case {filelib:is_file(P), Replace} of
        {true, false} -> {error, binary_to_list(Rel) ++ " exists: read it and use edit, or set replace"};
        _ ->
            ok = filelib:ensure_dir(P),
            Content = req(<<"content">>, A),
            ok = file:write_file(P, Content),
            {ok, io_lib:format("wrote ~ts (~b lines)", [Rel, lines(Content)])}
    end;

call(<<"run">>, A, #{root := Root, commands := Cmds}) ->
    Name = req(<<"name">>, A),
    case maps:find(Name, Cmds) of
        error -> {error, io_lib:format("no command ~ts; the project's commands: ~ts",
                                       [Name, lists:join(", ", lists:sort(maps:keys(Cmds)))])};
        {ok, #{cmd := Cmd, timeout := T}} ->
            T0 = erlang:monotonic_time(second),
            {Status, Out} = exec(["/bin/sh", "-c", Cmd], Root, T),
            Took = erlang:monotonic_time(second) - T0,
            {ok, [io_lib:format("~ts: ~ts after ~b s~n", [Name, status(Status), Took]), reduce(Out)]}
    end;

call(<<"test">>, A, #{root := Root}) ->
    Name = "^[a-z][a-zA-Z0-9_]*$",
    Args = case {maps:get(<<"test">>, A, <<>>), maps:get(<<"modules">>, A, <<>>)} of
        {T, _} when T =/= <<>> ->
            case binary:split(T, <<":">>) of
                [M, F] -> allowed(M, Name), allowed(F, Name), ["--test=" ++ binary_to_list(T)];
                _ -> throw({error, "test: module:function, e.g. eagent_jobs_test:cancel_test"})
            end;
        {_, Ms} when Ms =/= <<>> ->
            Mods = [string:trim(M) || M <- binary:split(Ms, <<",">>, [global]), string:trim(M) =/= <<>>],
            [allowed(M, Name) || M <- Mods],
            ["--module=" ++ lists:join(",", [binary_to_list(M) || M <- Mods])];
        _ -> throw({error, "give modules (e.g. eagent_jobs_test) or test (module:function)"})
    end,
    T0 = erlang:monotonic_time(second),
    {Status, Out0} = exec(["rebar3", "eunit" | Args], Root, ?TEST_TIMEOUT_S),
    Out = re:replace(Out0, "\e\\[[0-9;]*m", "", [global, {return, binary}]),
    Took = erlang:monotonic_time(second) - T0,
    {ok, [io_lib:format("eunit ~ts: ~ts after ~b s~n", [lists:join(" ", Args), status(Status), Took]),
          test_report(Out)]};

call(<<"eval">>, A, #{root := Root}) ->
    Expr0 = string:trim(req(<<"expression">>, A)),
    Expr = case binary:last(Expr0) of $. -> Expr0; _ -> <<Expr0/binary, ".">> end,
    File = filename:join(tmp_dir(), "code_mcp_eval_" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".erl"),
    ok = file:write_file(File, Expr),
    Pa = lists:append([["-pa", D] || D <- ebins(Root)]),
    Prog = "[F] = init:get_plain_arguments(), {ok, B} = file:read_file(F), "
           "R = try {ok, Ts, _} = erl_scan:string(unicode:characters_to_list(B)), "
           "{ok, Es} = erl_parse:parse_exprs(Ts), {value, V, _} = erl_eval:exprs(Es, erl_eval:new_bindings()), {ok, V} "
           "catch C:E:St -> {C, E, lists:sublist(St, 3)} end, "
           "case R of {ok, V1} -> io:format(\"~n=> ~tp~n\", [V1]); {C1, E1, S1} -> "
           "io:format(\"~n** ~p: ~tp~n   at ~tp~n\", [C1, E1, S1]) end, halt().",
    {Status, Out} = exec(["erl", "-noshell", "-noinput" | Pa] ++ ["-eval", Prog, "-extra", File], Root, ?EVAL_TIMEOUT_S),
    _ = file:delete(File),
    case Status of
        timeout -> {error, ["TIMED OUT after 30 s; output so far:
", clip(Out)]};
        _ -> {ok, clip(Out)}
    end;

call(<<"callers">>, A, #{root := Root}) ->
    M = req(<<"module">>, A), F = req(<<"function">>, A),
    Name = "^[a-z][a-zA-Z0-9_]*$",
    allowed(M, Name), allowed(F, Name),
    Arities = case maps:get(<<"arity">>, A, undefined) of
        N when is_integer(N), N >= 0 -> [N];
        _ -> lists:seq(0, 12)
    end,
    Dirs = [D || App <- project_apps(Root), D <- [filename:join([Root, "_build", "default", "lib", App, "ebin"])],
                 filelib:is_dir(D)],
    Dirs =/= [] orelse throw({error, "nothing compiled yet: run compile first"}),
    Prog = io_lib:format("xref:start(s), xref:set_default(s, [{warnings, false}, {verbose, false}]), "
                         "[xref:add_directory(s, D) || D <- ~p], "
                         "L = lists:usort(lists:append([case xref:q(s, lists:flatten(io_lib:format(\"E || ~~s:~~s/~~b\", [~s, ~s, Ar]))) of "
                         "{ok, Es} -> [{Ar, C} || {C, _} <- Es]; _ -> [] end || Ar <- ~p])), "
                         "case L of [] -> io:format(\"no callers in the project's applications~~n\"); "
                         "_ -> [io:format(\"~~s:~~s/~~b  <-  ~~s:~~s/~~b~~n\", [~p, ~p, Ar, Cm, Cf, Ca]) "
                         "|| {Ar, {Cm, Cf, Ca}} <- L] end, halt().",
                         [Dirs, io_lib:format("~p", [binary_to_list(M)]), io_lib:format("~p", [binary_to_list(F)]),
                          Arities, binary_to_list(M), binary_to_list(F)]),
    {_, Out} = exec(["erl", "-noshell", "-noinput", "-eval", lists:flatten(Prog)], Root, 120),
    {ok, clip(Out)};

call(<<"history">>, A, St = #{root := Root}) ->
    Rel = req(<<"path">>, A),
    _ = path(Rel, St),
    N = integer_to_list(min(max(1, int(maps:get(<<"n">>, A, 10))), 30)),
    Fmt = "--format=%h %ad %an: %s",
    Cmd = case {maps:get(<<"start">>, A, undefined), maps:get(<<"end">>, A, undefined), maps:get(<<"function">>, A, <<>>)} of
        {S, E, _} when is_integer(S), is_integer(E), E >= S ->
            ["git", "-C", Root, "blame", "--date=short", "-L", io_lib:format("~b,~b", [S, E]), "--", binary_to_list(Rel)];
        {_, _, Fun} when Fun =/= <<>> ->
            allowed(Fun, "^[a-z][a-zA-Z0-9_]*$"),
            ["git", "-C", Root, "log", "-n", N, "--date=short", Fmt,
             %% git's -L takes basic regular expressions: a plain ( is a parenthesis
             "-L", lists:flatten(["/^", binary_to_list(Fun), "(/,/^[a-z].*\\.$/:", binary_to_list(Rel)])];
        _ ->
            ["git", "-C", Root, "log", "-n", N, "--date=short", Fmt, "--stat", "--", binary_to_list(Rel)]
    end,
    {_, Out} = exec([lists:flatten(X) || X <- Cmd], Root, 60),
    {ok, clip(case Out of <<>> -> <<"no history (a new file?)">>; _ -> Out end)};

call(<<"os_doc">>, A, #{root := Root}) ->
    Topic = string:trim(req(<<"topic">>, A)),
    allowed(Topic, "^[0-9a-z_ .-]{1,40}$"),
    case os_note(Topic) of
        {ok, Note} -> {ok, Note};
        none ->
            Man = [binary_to_list(W) || W <- binary:split(Topic, <<" ">>, [global, trim_all])],
            case os:find_executable("man") of
                false -> {error, ["no man pages in this container; notes exist on: ", lists:join(", ", os_notes())]};
                _ ->
                    {S, Out} = exec(["/bin/sh", "-c", "MANWIDTH=100 man -P cat \"$@\" 2>&1 | col -bx | head -400", "man" | Man],
                                    Root, 30),
                    case S of
                        0 -> {ok, clip(Out)};
                        _ -> {error, ["no man page for ", Topic, "; notes exist on: ", lists:join(", ", os_notes())]}
                    end
            end
    end;

call(<<"outline">>, A, St) ->
    Rel = req(<<"path">>, A),
    case erl_forms(path(Rel, St)) of
        {ok, Mod, Funs, Other} ->
            Exports = [io_lib:format("~ts/~b", [N, Ar]) || {export, L} <- Other, {N, Ar} <- L],
            Recs = [R || {record, R} <- Other],
            Behs = [B || {behaviour, B} <- Other],
            FunLines = [io_lib:format("  ~ts/~b  lines ~b-~b~ts", [N, Ar, S, E, case Sp of none -> ""; _ -> " (spec)" end])
                        || #{name := N, arity := Ar, start := S, 'end' := E, spec := Sp} <- Funs],
            {ok, [io_lib:format("module ~ts~n", [Mod]),
                  [["behaviours: ", lists:join(", ", Behs), "\n"] || Behs =/= []],
                  ["exports: ", lists:join(", ", Exports), "\n"],
                  [["records: ", lists:join(", ", Recs), "\n"] || Recs =/= []],
                  io_lib:format("functions (~b):~n", [length(Funs)]), lists:join("\n", FunLines)]};
        {error, Why} -> {error, Why}
    end;

call(<<"read_function">>, A, St) ->
    Rel = req(<<"path">>, A),
    P = path(Rel, St),
    case find_function(P, req(<<"name">>, A), maps:get(<<"arity">>, A, undefined)) of
        {ok, #{from := From, 'end' := End}, Lines} ->
            Part = lists:sublist(Lines, From, End - From + 1),
            {ok, clip([io_lib:format("~ts lines ~b-~b~n", [Rel, From, End]),
                       [[integer_to_list(From + I - 1), ": ", L, "\n"] || {I, L} <- lists:enumerate(Part)]])};
        {error, Why} -> {error, Why}
    end;

call(<<"compile_module">>, A, St) ->
    P = path(req(<<"path">>, A), St),
    {ok, compile_report(P, St)};

call(<<"replace_function">>, A, St) ->
    Rel = req(<<"path">>, A),
    P = path(Rel, St),
    Name = req(<<"name">>, A),
    New0 = req(<<"new">>, A),
    New = case binary:last(New0) of $\n -> New0; _ -> <<New0/binary, "\n">> end,
    case find_function(P, Name, maps:get(<<"arity">>, A, undefined)) of
        {error, Why} -> {error, Why};
        {ok, #{arity := Ar, code_from := CF, 'end' := End}, Lines} ->
            case parses_as(New, binary_to_atom(Name), Ar) of
                {error, Why} -> {error, ["nothing changed: ", Why]};
                ok ->
                    Before = lists:sublist(Lines, CF - 1),
                    After = lists:nthtail(End, Lines),
                    ok = file:write_file(P, [[[L, "\n"] || L <- Before], New, lists:join("\n", After)]),
                    {ok, [io_lib:format("replaced ~ts/~b in ~ts (lines ~b-~b, now ~b lines)~n",
                                        [Name, Ar, Rel, CF, End, lines(New)]),
                          compile_report(P, St)]}
            end
    end;

call(<<"add_function">>, A, St) ->
    Rel = req(<<"path">>, A),
    P = path(Rel, St),
    New0 = req(<<"new">>, A),
    New = case binary:last(New0) of $\n -> New0; _ -> <<New0/binary, "\n">> end,
    case first_function(New) of
        {error, Why} -> {error, ["nothing changed: ", Why]};
        {ok, Name, Ar} ->
            case erl_forms(P) of
                {error, Why} -> {error, Why};
                {ok, _, Funs, _} ->
                    case [x || #{name := N, arity := FA} <- Funs, N =:= atom_to_list(Name), FA =:= Ar] of
                        [_ | _] -> {error, io_lib:format("~ts/~b exists already: use replace_function", [Name, Ar])};
                        [] ->
                            {ok, Bin} = file:read_file(P),
                            Lines = binary:split(Bin, <<"\n">>, [global]),
                            At = case maps:get(<<"after">>, A, <<>>) of
                                     <<>> -> length(Lines);
                                     Aft -> after_line(Funs, Aft, length(Lines))
                                 end,
                            case At of
                                {error, Why} -> {error, Why};
                                _ ->
                                    {Before, After} = lists:split(min(At, length(Lines)), Lines),
                                    Out = [lists:join("\n", Before), "\n\n", New,
                                           case After of [] -> []; _ -> ["\n", lists:join("\n", After)] end],
                                    ok = file:write_file(P, Out),
                                    {ok, [io_lib:format("added ~ts/~b to ~ts after line ~b~n", [Name, Ar, Rel, At]),
                                          compile_report(P, St)]}
                            end
                    end
            end
    end;

call(<<"otp_doc">>, A, _St) ->
    ModB = req(<<"module">>, A),
    re:run(ModB, "^[a-z][a-zA-Z0-9_]*$", [{capture, none}]) =:= match
        orelse throw({error, "module: an Erlang module name, e.g. unicode"}),
    Mod = binary_to_atom(ModB),
    case code:which(Mod) of
        non_existing -> {error, io_lib:format("no module ~ts in this Erlang installation", [ModB])};
        _ ->
            case maps:get(<<"function">>, A, undefined) of
                undefined -> {ok, clip(module_doc(Mod))};
                F when is_binary(F) -> {ok, clip(function_doc(Mod, F, maps:get(<<"arity">>, A, undefined)))}
            end
    end;

call(Name, _, _) ->
    {error, io_lib:format("unknown tool ~ts", [Name])}.

%% The first function of a text, parsed: {ok, Name, Arity}.
first_function(Text) ->
    Tmp = filename:join("/tmp", "code_mcp_" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".erl"),
    ok = file:write_file(Tmp, Text),
    R = (catch epp_dodger:parse_file(Tmp)),
    _ = file:delete(Tmp),
    case R of
        {ok, Forms} ->
            case {[F || F <- Forms, erl_syntax:type(F) =:= error_marker],
                  [F || F <- Forms, erl_syntax:type(F) =:= function]} of
                {[E | _], _} -> {error, io_lib:format("the new text does not parse: ~0p", [erl_syntax:error_marker_info(E)])};
                {[], [F | _]} -> {ok, erl_syntax:atom_value(erl_syntax:function_name(F)), erl_syntax:function_arity(F)};
                {[], []} -> {error, "the new text has no function"}
            end;
        Other -> {error, io_lib:format("the new text does not parse: ~0p", [Other])}
    end.

%% The line after which to insert: after the function named (name or name/arity).
after_line(Funs, Aft, _Total) ->
    {N, Ar} = case string:split(binary_to_list(Aft), "/") of
                  [Nm, AS] -> {Nm, list_to_integer(AS)};
                  [Nm] -> {Nm, any}
              end,
    case [E || #{name := FN, arity := FA, 'end' := E} <- Funs, FN =:= N, Ar =:= any orelse FA =:= Ar] of
        [] -> {error, io_lib:format("no function ~ts to add after (outline lists them)", [Aft])};
        Ends -> lists:max(Ends)
    end.

%% ---------------------------------------------------------------- OTP docs

%% A module's summary and its exported functions (EEP-48 doc chunks).
module_doc(Mod) ->
    Exports = lists:usort([{F, A} || {F, A} <- Mod:module_info(exports), F =/= module_info]),
    Summary = case code:get_doc(Mod) of
                  {ok, {docs_v1, _, _, _, #{<<"en">> := D}, _, _}} -> first_paragraph(D);
                  _ -> <<"(no documentation in this installation)">>
              end,
    [io_lib:format("module ~ts~n~ts~n~nexported functions (~b):~n", [Mod, Summary, length(Exports)]),
     lists:join(", ", [io_lib:format("~ts/~b", [F, A]) || {F, A} <- Exports])].

%% A function's signature, -spec (from OTP's source) and documentation.
function_doc(Mod, FB, Arity) ->
    F = binary_to_list(FB),
    Docs = case code:get_doc(Mod) of
               {ok, {docs_v1, _, _, _, _, _, Entries}} ->
                   [{A, Sig, D} || {{function, Fn, A}, _, Sig, D, _} <- Entries, atom_to_list(Fn) =:= F,
                                   Arity =:= undefined orelse A =:= Arity];
               _ -> []
           end,
    Exported = [A || {Fn, A} <- Mod:module_info(exports), atom_to_list(Fn) =:= F,
                     Arity =:= undefined orelse A =:= Arity],
    case {Docs, Exported} of
        {[], []} -> io_lib:format("~ts has no exported function ~ts~ts (otp_doc with the module alone lists them)",
                                  [Mod, F, case Arity of undefined -> ""; _ -> io_lib:format("/~b", [Arity]) end]);
        _ ->
            Arities = lists:usort([A || {A, _, _} <- Docs] ++ Exported),
            [[begin
                  {Sig, Text} = case lists:keyfind(A, 1, Docs) of
                                    {A, S, #{<<"en">> := T}} -> {S, T};
                                    {A, S, _} -> {S, <<"(no documentation)">>};
                                    false -> {[], <<"(no documentation)">>}
                                end,
                  [io_lib:format("== ~ts:~ts/~b~n", [Mod, F, A]),
                   [[S, "\n"] || S <- Sig],
                   otp_spec(Mod, F, A), "\n", Text, "\n\n"]
              end || A <- Arities]]
    end.

%% The -spec of Mod:F/A, from OTP's own source when it is installed.
otp_spec(Mod, F, A) ->
    Src = case filelib:find_source(code:which(Mod)) of
              {ok, S} -> S;
              _ -> filename:join([code:lib_dir(app_of(Mod)), "src", atom_to_list(Mod) ++ ".erl"])
          end,
    case catch erl_forms(Src) of
        {ok, _, Funs, _} ->
            case [Sp || #{name := N, arity := Ar, spec := {SS, SE} = Sp} <- Funs, N =:= F, Ar =:= A, SS > 0, SE >= SS] of
                [{SS, SE} | _] ->
                    {ok, Bin} = file:read_file(Src),
                    Lines = binary:split(Bin, <<"\n">>, [global]),
                    [lists:join("\n", lists:sublist(Lines, SS, SE - SS + 1)), "\n"];
                [] -> []
            end;
        _ -> []
    end.

app_of(Mod) ->
    case application:get_application(Mod) of
        {ok, App} -> App;
        undefined ->
            case filename:split(code:which(Mod)) of
                Parts when length(Parts) >= 3 ->
                    list_to_atom(hd(string:split(lists:nth(length(Parts) - 2, Parts), "-")));
                _ -> stdlib
            end
    end.

first_paragraph(D) ->
    hd(binary:split(D, <<"\n\n">>)).

%% ---------------------------------------------------------------- Erlang

%% The module's functions (name, arity, lines, the -spec and the comment
%% above), and its other attributes. epp_dodger keeps macros as they are and
%% needs no include paths: it reads a module whatever its build needs.
erl_forms(P) ->
    case catch epp_dodger:parse_file(P, [{no_fail, true}]) of
        {ok, Forms} ->
            {ok, Bin} = file:read_file(P),
            Lines = binary:split(Bin, <<"\n">>, [global]),
            Total = length(Lines),
            Starts = [{line(F), F} || F <- Forms, line(F) > 0],
            Ends = lists:zip([S || {S, _} <- Starts], tl([S || {S, _} <- Starts]) ++ [Total + 1]),
            Info = [{S, form_end(Lines, S, Next), F} || {{S, F}, {S, Next}} <- lists:zip(Starts, Ends)],
            Mod = hd([atom_to_list(erl_syntax:atom_value(hd(erl_syntax:attribute_arguments(F))))
                      || {_, _, F} <- Info, attr(F) =:= module] ++ ["?"]),
            Specs = maps:from_list([{spec_key(F), {S, E}} || {S, E, F} <- Info, attr(F) =:= spec,
                                                            spec_key(F) =/= undefined]),
            Funs = [begin
                        N = atom_to_list(erl_syntax:atom_value(erl_syntax:function_name(F))),
                        Ar = erl_syntax:function_arity(F),
                        Spec = maps:get({N, Ar}, Specs, none),
                        CodeFrom = case Spec of {SS, _} when SS < S -> SS; _ -> S end,
                        #{name => N, arity => Ar, start => S, 'end' => E, spec => Spec, code_from => CodeFrom,
                          from => comment_start(Lines, CodeFrom)}
                    end || {S, E, F} <- Info, erl_syntax:type(F) =:= function],
            Other = lists:append([other(F) || {_, _, F} <- Info]),
            {ok, Mod, Funs, Other};
        {error, Why} -> {error, io_lib:format("cannot parse: ~0p", [Why])};
        Crash -> {error, io_lib:format("cannot parse: ~0p", [Crash])}
    end.

line(F) ->
    case erl_syntax:get_pos(F) of
        L when is_integer(L) -> L;
        A -> case catch erl_anno:line(A) of L when is_integer(L) -> L; _ -> 0 end
    end.

attr(F) ->
    case erl_syntax:type(F) of
        attribute ->
            case catch erl_syntax:atom_value(erl_syntax:attribute_name(F)) of
                A when is_atom(A) -> A;
                _ -> undefined
            end;
        _ -> undefined
    end.

spec_key(F) ->
    case catch erl_syntax:revert(F) of
        {attribute, _, spec, {{N, Ar}, _}} -> {atom_to_list(N), Ar};
        {attribute, _, spec, {{_M, N, Ar}, _}} -> {atom_to_list(N), Ar};
        _ -> undefined
    end.

other(F) ->
    case {attr(F), catch erl_syntax:revert(F)} of
        {export, {attribute, _, export, L}} -> [{export, [{atom_to_list(N), A} || {N, A} <- L]}];
        {record, {attribute, _, record, {R, _}}} -> [{record, atom_to_list(R)}];
        {behaviour, {attribute, _, behaviour, B}} -> [{behaviour, atom_to_list(B)}];
        {behavior, {attribute, _, behavior, B}} -> [{behaviour, atom_to_list(B)}];
        _ -> []
    end.

%% The form's last line: before the next form, without the blank lines and
%% comments that lead into it.
form_end(Lines, Start, Next) ->
    Cands = lists:seq(Next - 1, Start, -1),
    hd([L || L <- Cands, keep(lists:nth(L, Lines))] ++ [Start]).

keep(Line) ->
    T = string:trim(Line),
    T =/= <<>> andalso binary:first(T) =/= $%.

%% The comment lines directly above a function belong to it when read.
comment_start(Lines, From) when From > 1 ->
    Prev = string:trim(lists:nth(From - 1, Lines)),
    case Prev of
        <<"%", _/binary>> -> comment_start(Lines, From - 1);
        _ -> From
    end;
comment_start(_, From) -> From.

find_function(P, Name, Arity) ->
    case erl_forms(P) of
        {ok, _Mod, Funs, _} ->
            {ok, Bin} = file:read_file(P),
            Lines = binary:split(Bin, <<"\n">>, [global]),
            N = binary_to_list(Name),
            case [F || #{name := FN, arity := FA} = F <- Funs, FN =:= N, Arity =:= undefined orelse FA =:= Arity] of
                [F] -> {ok, F, Lines};
                [] -> {error, io_lib:format("no function ~ts~ts in this module (outline lists them; to add a new "
                                            "function, use add_function)",
                                            [Name, case Arity of undefined -> ""; _ -> io_lib:format("/~b", [Arity]) end])};
                Many -> {error, io_lib:format("~ts has several arities (~ts): give arity",
                                              [Name, lists:join(", ", [integer_to_list(A) || #{arity := A} <- Many])])}
            end;
        {error, Why} -> {error, Why}
    end.

%% The new text parses, and its first function is Name/Arity.
parses_as(Text, Name, Arity) ->
    Tmp = filename:join("/tmp", "code_mcp_" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".erl"),
    ok = file:write_file(Tmp, Text),
    R = (catch epp_dodger:parse_file(Tmp)),
    _ = file:delete(Tmp),
    case R of
        {ok, Forms} ->
            Errors = [F || F <- Forms, erl_syntax:type(F) =:= error_marker],
            Funs = [{erl_syntax:atom_value(erl_syntax:function_name(F)), erl_syntax:function_arity(F)}
                    || F <- Forms, erl_syntax:type(F) =:= function],
            case {Errors, Funs} of
                {[E | _], _} -> {error, io_lib:format("the new text does not parse: ~0p",
                                                     [erl_syntax:error_marker_info(E)])};
                {[], [{Name, Arity} | _]} -> ok;
                {[], [{N, A} | _]} -> {error, io_lib:format("the new text's first function is ~ts/~b, not ~ts/~b",
                                                          [N, A, Name, Arity])};
                {[], []} -> {error, "the new text has no function"}
            end;
        Other -> {error, io_lib:format("the new text does not parse: ~0p", [Other])}
    end.

%% Compile one module in memory with the project's include paths: what the
%% compiler says, with line numbers.
compile_report(P, #{root := Root}) ->
    AppDir = filename:dirname(filename:dirname(P)),
    Incs = [filename:join(AppDir, "include"), filename:join(AppDir, "src"), filename:dirname(P), Root]
        ++ filelib:wildcard(filename:join([Root, "apps", "*", "include"]))
        ++ filelib:wildcard(filename:join([Root, "_build", "default", "lib", "*", "include"])),
    _ = [code:add_patha(D) || D <- filelib:wildcard(filename:join([Root, "_build", "default", "lib", "*", "ebin"]))],
    Opts = [binary, return_errors, return_warnings, {d, 'TEST'}] ++ [{i, I} || I <- Incs],
    Rel = lists:nthtail(length(Root) + 1, P),
    Fmt = fun(Ws) -> [io_lib:format("~ts:~ts: ~ts~n", [Rel, loc(L), M:format_error(D)])
                      || {_, Es} <- Ws, {L, M, D} <- Es] end,
    case compile:file(P, Opts) of
        {ok, _, _, []} -> "compile: ok, no warnings";
        {ok, _, _, Ws} -> ["compile: ok, with warnings:\n", Fmt(Ws)];
        {error, Es, Ws} -> ["compile: FAILED\n", Fmt(Es), Fmt(Ws)]
    end.

loc({L, C}) -> io_lib:format("~b:~b", [L, C]);
loc(L) when is_integer(L) -> integer_to_list(L);
loc(_) -> "?".

%% ---------------------------------------------------------------- test, eval, xref, notes

%% eunit's answer for the model: the counts, every failure in full (the
%% assertion, expected, got), compile errors; else the error lines and tail.
test_report(Out) ->
    Summary = case re:run(Out, "(?m)^\\s*(\\d+ tests?, \\d+ failures?[^\\n]*)$", [{capture, [1], binary}]) of
        {match, [S]} -> [S, "\n"];
        nomatch -> []
    end,
    Failures = case binary:split(Out, <<"Failures:">>) of
        [_, Rest] -> ["Failures:", hd(binary:split(Rest, <<"\nFinished in">>))];
        _ -> []
    end,
    case {Summary, Failures} of
        {[], []} -> reduce(Out);
        _ -> clip([Summary, Failures])
    end.

ebins(Root) ->
    filelib:wildcard(filename:join([Root, "_build", "default", "lib", "*", "ebin"])) ++
    filelib:wildcard(filename:join([Root, "_build", "test", "lib", "*", "test"])).

project_apps(Root) ->
    case file:list_dir(filename:join(Root, "apps")) of
        {ok, Apps} -> lists:sort(Apps);
        _ -> [filename:basename(Root)]
    end.

tmp_dir() ->
    case os:getenv("TMPDIR") of
        D when is_list(D), D =/= "" -> D;
        _ -> "/tmp"
    end.

allowed(B, Re) ->
    re:run(B, Re, [{capture, none}]) =:= match orelse throw({error, io_lib:format("not allowed here: ~ts", [B])}).

os_notes() -> ["process_groups", "signals", "ports_and_timeouts"].

os_note(<<"process_groups">>) -> {ok,
    "Process groups (POSIX). Every process belongs to a process group; a child inherits its parent's.\n"
    "- setsid(1) / setsid(2): run a program as the leader of a new session and process group (its pgid = its pid).\n"
    "  `setsid prog args` (util-linux); `setsid -w` waits for it. A port started via /bin/sh -c 'exec setsid ...' makes\n"
    "  the port's OS pid the group's id.\n"
    "- kill(1)/kill(2) with a negative pid signals the whole group: `kill -TERM -- -PGID`, `kill -9 -- -PGID`.\n"
    "  Killing only the leader's pid leaves its children running (orphans re-parented to init).\n"
    "- In Erlang: erlang:port_info(Port, os_pid) gives the OS pid; os:cmd(\"kill -9 -- -\" ++ integer_to_list(Pid))\n"
    "  kills the group if the port's program is a group leader (started under setsid). port_close/1 only closes the\n"
    "  pipes: the program gets EOF/SIGPIPE, not a signal, and may keep running.\n"
    "- ps -o pid,pgid,cmd shows groups; pgrep -g PGID lists a group's members.\n"};
os_note(<<"signals">>) -> {ok,
    "Signals. TERM (15) asks a process to stop; KILL (9) cannot be caught; INT (2) is Ctrl-C; HUP (1) a lost\n"
    "terminal; CHLD tells a parent a child ended. A killed child stays a zombie until its parent waits for it.\n"
    "- The BEAM handles SIGTERM by stopping the node (init:stop); os:set_signal/2 changes that.\n"
    "- A port's program gets no signal when the port closes: it sees its stdin close (EOF).\n"
    "- Exit status of a program killed by signal N is 128+N in a shell (137 for KILL), and exit_status gives that.\n"};
os_note(<<"ports_and_timeouts">>) -> {ok,
    "Ports and timeouts. open_port({spawn_executable, Exe}, [{args, A}, exit_status, ...]) starts one OS process;\n"
    "{spawn, Cmd} goes through /bin/sh, which may add a shell process between the port and the program.\n"
    "- On a timeout, port_close/1 does not kill the program or its children. Kill by OS pid (port_info os_pid),\n"
    "  and to take its children too, start it as a group leader (setsid) and kill the group: kill -9 -- -Pid.\n"
    "- {exit_status, S} arrives after the program exits; stderr is separate unless stderr_to_stdout.\n"
    "- Output can arrive in several {data, D} messages: collect until exit_status.\n"};
os_note(_) -> none.

%% ---------------------------------------------------------------- helpers

req(K, A) ->
    case maps:get(K, A, undefined) of
        V when is_binary(V) -> V;
        _ -> throw({error, io_lib:format("~ts is required (a string)", [K])})
    end.

int(N) when is_integer(N) -> N;
int(B) when is_binary(B) -> binary_to_integer(B);
int(_) -> 1.

lines(<<>>) -> 0;
lines(B) -> length(binary:matches(B, <<"\n">>)) + case binary:last(B) of $\n -> 0; _ -> 1 end.

%% A path inside the root: relative, no "..", no symlink leading out.
path(<<>>, #{root := Root}) -> Root;
path(<<".">>, #{root := Root}) -> Root;
path(Rel, #{root := Root}) when is_binary(Rel) ->
    R0 = binary_to_list(Rel),
    %% an absolute path inside the worktree is taken as its relative path
    %% (models write them: card t2, 2026-11-26)
    R = case filename:pathtype(R0) of
            relative -> R0;
            _ ->
                case lists:prefix(Root ++ "/", R0) of
                    true -> lists:nthtail(length(Root) + 1, R0);
                    false -> throw({error, "paths are relative to the worktree"})
                end
        end,
    case filelib:safe_relative_path(R, Root) of
        unsafe -> throw({error, "the path leaves the worktree"});
        Safe ->
            Full = filename:join(Root, Safe),
            case inside(real(Full), Root) of
                true -> Full;
                false -> throw({error, "the path leaves the worktree"})
            end
    end.

inside(P, Root) -> P =:= Root orelse lists:prefix(Root ++ "/", P).

%% The path with its existing part's symlinks resolved.
real(P) ->
    case file:read_link_all(P) of
        {ok, Target} -> real(filename:absname(Target, filename:dirname(P)));
        {error, _} ->
            case filename:dirname(P) of
                P -> P;
                Dir -> filename:join(real_dir(Dir), filename:basename(P))
            end
    end.

real_dir(D) ->
    case file:read_link_info(D) of
        {ok, _} -> norm(real(D));
        {error, _} ->
            case filename:dirname(D) of D -> D; Up -> filename:join(real_dir(Up), filename:basename(D)) end
    end.

norm(D) -> filename:absname(D).

clip(IoData) ->
    B = unicode:characters_to_binary(IoData),
    case string:length(B) > ?MAX_TEXT of
        true -> [string:slice(B, 0, ?MAX_TEXT), io_lib:format("~n... (clipped at ~b characters)", [?MAX_TEXT])];
        false -> B
    end.

status(0) -> "passed (exit 0)";
status(timeout) -> "TIMED OUT";
status(N) -> io_lib:format("FAILED (exit ~b)", [N]).

%% The error lines (with a line before and after) and the tail.
reduce(Out) ->
    Lines = binary:split(Out, <<"\n">>, [global]),
    Err = fun(L) -> re:run(L, "(?i)(error|failed|failure|exception|undefined|warning:|\\*\\*|assert|crash|"
                                  "cannot|not found|syntax)", [{capture, none}]) =:= match end,
    Idx = [I || {I, L} <- lists:enumerate(Lines), Err(L)],
    Keep = lists:usort([J || I <- lists:sublist(Idx, 40), J <- [I - 1, I, I + 1], J >= 1, J =< length(Lines)]),
    ErrPart = case Keep of
                  [] -> [];
                  _ -> ["error lines:\n", [[lists:nth(J, Lines), "\n"] || J <- Keep], "\n"]
              end,
    Tail = lists:nthtail(max(0, length(Lines) - ?OUT_TAIL), Lines),
    clip([ErrPart, "end of output:\n", lists:join("\n", Tail)]).

%% Run a command (argv, no shell unless asked) in Dir; at most T seconds.
exec([Prog | Args], Dir, T) ->
    Exe = case filename:pathtype(Prog) of
              absolute -> Prog;
              _ -> os:find_executable(Prog)
          end,
    case Exe of
        false -> {127, <<(list_to_binary(Prog))/binary, ": not found">>};
        _ ->
            Port = open_port({spawn_executable, Exe},
                             [{args, Args}, {cd, Dir}, binary, exit_status, stderr_to_stdout, hide]),
            collect(Port, [], erlang:monotonic_time(millisecond) + T * 1000)
    end.

collect(Port, Acc, Deadline) ->
    Left = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, D}} -> collect(Port, [D | Acc], Deadline);
        {Port, {exit_status, S}} -> {S, valid_utf8(iolist_to_binary(lists:reverse(Acc)))}
    after Left ->
        {os_pid, OsPid} = erlang:port_info(Port, os_pid),
        _ = os:cmd("kill -9 " ++ integer_to_list(OsPid)),
        catch port_close(Port),
        {timeout, valid_utf8(iolist_to_binary(lists:reverse(Acc)))}
    end.

%% A program's output as valid UTF-8: a byte that isn't is shown as \\xNN.
%% Output with invalid UTF-8 (eval of <<16#e9>>, a test printing raw bytes)
%% crashed the reply: in round 3, 91 of 185 eval calls failed that way,
%% most of them on the card about invalid UTF-8.
-spec valid_utf8(binary()) -> binary().
valid_utf8(B) ->
    case unicode:characters_to_binary(B) of
        Ok when is_binary(Ok) -> Ok;
        {_, Good, <<Bad, Rest/binary>>} ->
            <<Good/binary, (list_to_binary(io_lib:format("\\x~2.16.0B", [Bad])))/binary, (valid_utf8(Rest))/binary>>;
        {_, Good, <<>>} -> Good
    end.

%% The project's commands: name -> #{cmd, timeout}.
load_commands(File0, Root) ->
    File = case File0 of undefined -> filename:join(Root, ".eagent/commands.json"); F -> F end,
    case file:read_file(File) of
        {ok, Bin} ->
            maps:from_list([{K, command(V)} || {K, V} <- maps:to_list(json:decode(Bin))]);
        {error, _} -> #{}
    end.

command(#{<<"cmd">> := C} = V) -> #{cmd => binary_to_list(C), timeout => maps:get(<<"timeout">>, V, ?RUN_TIMEOUT_S)};
command(C) when is_binary(C) -> #{cmd => binary_to_list(C), timeout => ?RUN_TIMEOUT_S}.

%% ---------------------------------------------------------------- build

%% One self-contained escript with this module in it.
build(Out) ->
    {ok, _, Beam} = compile:file(?FILE, [binary, report]),
    ok = escript:create(Out, [shebang, {emu_args, "-escript main code_mcp"},
                              {archive, [{"code_mcp.beam", Beam}], []}]),
    {ok, #file_info{mode = M}} = file:read_file_info(Out),
    ok = file:change_mode(Out, M bor 8#111),
    ok.
