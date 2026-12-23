%%% sandbox_test.erl — code runs: refusal where they cannot be confined, and
%%% (where they can: inside the image with docker/seccomp-sandbox.json, see
%%% `make test-sandbox`) the isolation itself.
-module(sandbox_test).
-include_lib("eunit/include/eunit.hrl").

-define(IMAGE_ROOT, "/opt/sandbox/root").

%% -- Anywhere ---------------------------------------------------------------------

available_follows_links_inside_root_test() ->
    Root = tmp_root(),
    try
        ok = filelib:ensure_dir(filename:join(Root, "usr/lib/python3.14/x")),
        ok = filelib:ensure_dir(filename:join(Root, "usr/bin/x")),
        ok = file:write_file(filename:join(Root, "usr/lib/python3.14/python3.14"), <<>>),
        ok = file:make_symlink("../lib/python3.14/python3.14", filename:join(Root, "usr/bin/python3")),
        %% absolute link: resolved inside the root, not on the host
        ok = filelib:ensure_dir(filename:join(Root, "bin/x")),
        ok = file:make_symlink("/bin/busybox", filename:join(Root, "bin/sh")),
        ?assertEqual([python], sandbox_runner:available(Root))
    after
        file:del_dir_r(Root)
    end.

%% Without a working confinement nothing runs, and info/0 says why.
refuses_when_it_cannot_confine_test_() ->
    {setup,
     fun() ->
         Root = tmp_root(),
         ok = filelib:ensure_dir(filename:join(Root, "work/x")),
         ok = filelib:ensure_dir(filename:join(Root, "bin/x")),
         ok = file:write_file(filename:join(Root, "bin/sh"), <<>>),
         start(Root),
         Root
     end,
     fun(Root) -> stop(), file:del_dir_r(Root) end,
     fun(Root) ->
         Confines = sandbox_runner:probe(Root) =:= ok,
         [?_test(case Confines of
                     true -> ok;                         %% a host that can: nothing to refuse
                     false ->
                         ?assertMatch(#{status := <<"unavailable: ", _/binary>>},
                                      sandbox_manager:info()),
                         ?assertMatch({error, {sandbox_unavailable, _}},
                                      sandbox_manager:execute(<<"t">>, shell, <<"echo hi">>)),
                         ?assertMatch({error, {sandbox_unavailable, _}},
                                      sandbox_manager:create(<<"t">>, shell))
                 end)]
     end}.

disabled_test_() ->
    {setup,
     fun() -> os:putenv("SANDBOX_ENABLED", "false"), start(tmp_root()) end,
     fun(_) -> stop(), os:unsetenv("SANDBOX_ENABLED") end,
     [?_assertEqual({error, sandbox_disabled}, sandbox_manager:execute(<<"t">>, python, <<"1">>)),
      ?_assertMatch(#{status := <<"disabled">>}, sandbox_manager:info())]}.

%% -- Where runs can be confined -----------------------------------------------------

isolation_test_() ->
    case filelib:is_dir(?IMAGE_ROOT) andalso sandbox_runner:probe(?IMAGE_ROOT) =:= ok of
        false ->
            [];                                          %% not inside the image: skipped
        true ->
            {setup, fun() -> start(?IMAGE_ROOT) end, fun(_) -> stop() end,
             {timeout, 120,
              [fun runs_and_reports_exit/0, fun nothing_of_eagent_inside/0,
               fun no_way_out/0, fun limits_hold/0, fun persistent_keeps_files/0,
               fun languages/0]}}
    end.

runs_and_reports_exit() ->
    ?assertEqual({ok, <<"hi\n">>}, x(shell, <<"echo hi">>)),
    ?assertEqual({exit, 3, <<"out\nerr\n">>}, x(shell, <<"echo out; echo err >&2; exit 3">>)),
    ?assertMatch({error, {unknown_language, _}}, x(cobol, <<"x">>)).

nothing_of_eagent_inside() ->
    os:putenv("SANDBOX_TEST_SECRET", "s3cret"),
    {ok, Env} = x(shell, <<"env">>),
    ?assertEqual(nomatch, binary:match(Env, <<"s3cret">>)),
    ?assertEqual(nomatch, binary:match(Env, <<"TOKEN">>)),
    {ok, Who} = x(shell, <<"id -u; hostname; echo $$; ls /proc 2>&1 | head -1; ls / | tr '\\n' ' '">>),
    [<<"1000">>, <<"sandbox">>, <<"2">>, NoProc, Root | _] = binary:split(Who, <<"\n">>, [global]),
    ?assertNotEqual(nomatch, binary:match(NoProc, <<"No such file">>)),
    ?assertEqual(nomatch, binary:match(Root, <<"app">>)),      %% eagent's /app is not there
    ?assertEqual(nomatch, binary:match(Root, <<"data">>)).

no_way_out() ->
    {ok, Net} = x(python, <<"import socket\ntry:\n    socket.create_connection(('1.1.1.1', 53), timeout=1); print('open')\n"
                            "except OSError: print('closed')\n">>),
    ?assertEqual(<<"closed\n">>, Net),
    {ok, Caps} = x(python, <<"import os, socket\n"
                             "def t(f):\n    try:\n        f(); return 'yes'\n    except OSError: return 'no'\n"
                             "print(t(lambda: socket.sethostname('x')), t(lambda: os.unshare(os.CLONE_NEWUSER)),"
                             " t(lambda: os.chroot('/work')), t(lambda: open('/etc/passwd', 'a')),"
                             " t(lambda: os.listdir('/work')))\n">>),
    ?assertEqual(<<"no no no no no\n">>, Caps).

limits_hold() ->
    ?assertEqual({error, timeout}, x(shell, <<"sleep 30">>, #{wall_time_ms => 1000})),
    ?assertEqual({error, {killed, sigxcpu}}, x(python, <<"while True: pass">>, #{cpu_time_sec => 1})),
    ?assertEqual({error, output_limit}, x(shell, <<"yes">>, #{max_output_kb => 16})),
    {exit, 1, Mem} = x(python, <<"bytearray(900 * 1024 * 1024)">>, #{memory_mb => 128}),
    ?assertNotEqual(nomatch, binary:match(Mem, <<"MemoryError">>)),
    {_, Procs} = x(shell, <<"for i in $(seq 1 40); do sleep 2 & done 2>&1 | head -1; echo done">>, #{max_procs => 8}),
    ?assertNotEqual(nomatch, binary:match(Procs, <<"fork">>)),
    %% asking above max_limits is capped, not refused
    ?assertEqual({ok, <<"ok\n">>}, x(shell, <<"echo ok">>, #{memory_mb => 999999})).

persistent_keeps_files() ->
    {ok, Id} = sandbox_manager:create(<<"t">>, python),
    O = #{sandbox_id => Id},
    {ok, _} = sandbox_manager:execute(<<"t">>, python, <<"open('n', 'w').write('42')">>, O),
    ?assertEqual({ok, <<"42\n">>}, sandbox_manager:execute(<<"t">>, python, <<"print(open('n').read())">>, O)),
    sandbox_manager:destroy(Id),
    timer:sleep(100),
    ?assertMatch({error, {not_found, _}}, sandbox_manager:execute(<<"t">>, python, <<"1">>, O)),
    %% a one-shot run leaves nothing behind
    {ok, _} = x(shell, <<"echo x > f">>),
    [Last | _] = lists:reverse(lists:sort([{S, I} || #{sandbox_id := I, started_at := S, persistent := false}
                                                     <- sandbox_manager:list(), is_integer(S)])),
    ?assertNot(filelib:is_dir(?IMAGE_ROOT ++ "/work/" ++ binary_to_list(element(2, Last)))).

languages() ->
    Langs = maps:get(languages, sandbox_manager:info()),
    [?assertMatch({ok, <<"ok", _/binary>>}, x(L, C)) || {L, C} <- [
        {erlang, <<"main(_) -> io:format(\"ok~n\").">>},
        {elixir, <<"IO.puts \"ok\"">>},
        {lua, <<"print('ok')">>},
        {python, <<"print('ok')">>}], lists:member(L, Langs)].

%% -- Helpers -----------------------------------------------------------------------

x(Lang, Code) -> x(Lang, Code, #{}).
x(Lang, Code, Limits) -> sandbox_manager:execute(<<"t">>, Lang, Code, #{limits => Limits}).

tmp_root() ->
    filename:join(element(2, file:get_cwd()),
                  "_build/test/sandbox_" ++ integer_to_list(erlang:unique_integer([positive]))).

start(Root) ->
    os:putenv("SANDBOX_ROOT", Root),
    _ = application:load(sandbox),
    {ok, _} = application:ensure_all_started(sandbox).

stop() ->
    application:stop(sandbox),
    os:unsetenv("SANDBOX_ROOT").
