%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% integrity_test.erl — what changed, said plainly (lines, users, metadata);
%% package changes informational except where no package writes; system
%% binaries against their packages' sums; dpkg's log read; a run: the
%% baseline first, then each change raised once on its component.
-module(integrity_test).
-include_lib("eunit/include/eunit.hrl").

st(Kind, Content) ->
    #{<<"kind">> => Kind, <<"exists">> => true, <<"mode">> => <<"644">>, <<"uid">> => 0, <<"gid">> => 0,
      <<"sha256">> => binary:encode_hex(crypto:hash(sha256, Content), lowercase), <<"content">> => Content}.

shadow(Users) ->
    #{<<"kind">> => <<"accounts">>, <<"exists">> => true, <<"mode">> => <<"640">>, <<"uid">> => 0, <<"gid">> => 42,
      <<"sha256">> => binary:encode_hex(crypto:hash(sha256, term_to_binary(Users)), lowercase), <<"users">> => Users}.

-define(PASSWD, <<"root:x:0:0:root:/root:/bin/bash\nalice:x:1000:1000::/home/alice:/bin/bash\n">>).

diff_test() ->
    Old = #{<<"/etc/passwd">> => st(<<"accounts">>, ?PASSWD),
            <<"/etc/shadow">> => shadow(#{<<"root">> => <<"h1">>, <<"alice">> => <<"h2">>}),
            <<"/root/.ssh/authorized_keys">> => st(<<"ssh_keys">>, <<"ssh-ed25519 AAAA admin@laptop\n">>),
            <<"/etc/cron.d/backup">> => st(<<"cron">>, <<"0 3 * * * root /usr/local/bin/backup\n">>),
            <<"/etc/sudoers">> => st(<<"sudo">>, <<"root ALL=(ALL:ALL) ALL\n">>)},
    New = Old#{<<"/etc/passwd">> := st(<<"accounts">>, <<?PASSWD/binary, "backdoor:x:0:0::/tmp:/bin/sh\n">>),
               <<"/etc/shadow">> := shadow(#{<<"root">> => <<"h1x">>, <<"alice">> => <<"h2">>, <<"backdoor">> => <<"h3">>}),
               <<"/root/.ssh/authorized_keys">> := st(<<"ssh_keys">>, <<"ssh-ed25519 AAAA admin@laptop\nssh-rsa BBBB evil\n">>),
               <<"/etc/ld.so.preload">> => st(<<"loader">>, <<"/lib/libhide.so\n">>),
               <<"/etc/sudoers">> := (maps:get(<<"/etc/sudoers">>, Old))#{<<"mode">> := <<"666">>}},
    New1 = maps:remove(<<"/etc/cron.d/backup">>, New),
    Cs = maps:from_list([{maps:get(path, C), C} || C <- integrity_diff:changes(Old, New1, false)]),
    ?assertEqual(lists:sort([<<"/etc/passwd">>, <<"/etc/shadow">>, <<"/root/.ssh/authorized_keys">>, <<"/etc/ld.so.preload">>,
                             <<"/etc/sudoers">>, <<"/etc/cron.d/backup">>]), lists:sort(maps:keys(Cs))),
    #{change := modified, severity := 4, component := <<"accounts">>, detail := PD} = maps:get(<<"/etc/passwd">>, Cs),
    ?assertNotEqual(nomatch, binary:match(PD, <<"Lines added:\n  backdoor:x:0:0::/tmp:/bin/sh">>)),
    #{severity := 3, detail := SD} = maps:get(<<"/etc/shadow">>, Cs),
    ?assertNotEqual(nomatch, binary:match(SD, <<"Entries added for: backdoor">>)),
    ?assertNotEqual(nomatch, binary:match(SD, <<"for: root">>)),
    ?assertEqual(nomatch, binary:match(SD, <<"h1">>)),                                   %% never a hash
    #{severity := 4, component := <<"ssh">>, detail := KD} = maps:get(<<"/root/.ssh/authorized_keys">>, Cs),
    ?assertNotEqual(nomatch, binary:match(KD, <<"ssh-rsa BBBB evil">>)),
    #{change := added, severity := 5, component := <<"os-linux">>} = maps:get(<<"/etc/ld.so.preload">>, Cs),
    #{change := metadata, detail := <<"mode: 644 -> 666\n">>} = maps:get(<<"/etc/sudoers">>, Cs),
    #{change := removed, severity := 2} = maps:get(<<"/etc/cron.d/backup">>, Cs),
    %% the same during a package change: informational, but not the keys or the preload
    Pkg = maps:from_list([{maps:get(path, C), maps:get(severity, C)} || C <- integrity_diff:changes(Old, New1, true)]),
    #{<<"/etc/passwd">> := 1, <<"/etc/shadow">> := 1, <<"/root/.ssh/authorized_keys">> := 4, <<"/etc/ld.so.preload">> := 5} = Pkg,
    %% nothing changed: nothing
    ?assertEqual([], integrity_diff:changes(Old, Old, false)).

line_diff_test() ->
    ?assertEqual({[<<"c">>, <<"a">>], [<<"b">>]}, integrity_diff:line_diff([<<"a">>, <<"b">>], [<<"a">>, <<"c">>, <<"a">>])).

package_activity_test() ->
    Log = <<"2026-12-22 22:33:05 startup archives unpack\n"
            "2026-12-22 22:33:05 upgrade antodon:amd64 0.1 0.2\n"
            "2026-12-22 22:33:06 status installed antodon:amd64 0.2\n"
            "2026-12-20 10:00:00 install old:amd64 <none> 1\n">>,
    {{Y, Mo, D}, {H, Mi, S}} = {{2026, 12, 22}, {22, 33, 5}},
    [U | _] = calendar:local_time_to_universal_time_dst({{Y, Mo, D}, {H, Mi, S}}),
    At = (calendar:datetime_to_gregorian_seconds(U) - 62167219200) * 1000,
    [#{action := <<"upgrade">>, package := <<"antodon:amd64">>, at := At}] =
        integrity:package_activity(Log, At - 600_000, At + 600_000),
    ?assertEqual([], integrity:package_activity(Log, undefined, At)).

binaries_test() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/integrity_bins"),
    _ = file:del_dir_r(Dir),
    ok = filelib:ensure_path(filename:join(Dir, "info")),
    Good = filename:join(Dir, "good"), Bad = filename:join(Dir, "bad"),
    ok = file:write_file(Good, <<"the real program">>),
    ok = file:write_file(Bad, <<"a trojan">>),
    Rel = fun(P) -> string:trim(P, leading, "/") end,
    Md5 = fun(B) -> binary:encode_hex(crypto:hash(md5, B), lowercase) end,
    ok = file:write_file(filename:join([Dir, "info", "openssh-server.md5sums"]),
                         [Md5(<<"the real program">>), "  ", Rel(Good), "\n", Md5(<<"the original">>), "  ", Rel(Bad), "\n"]),
    %% good matches, bad does not, a missing file is skipped, an unlisted one is unknown
    #{checked := 2, unknown := 1, mismatched := [#{path := BadB, package := <<"openssh-server">>}]} =
        integrity:binaries([Good, Bad, Good ++ ".missing", write(filename:join(Dir, "notlisted"))], filename:join(Dir, "info")),
    ?assertEqual(list_to_binary(Bad), BadB).

write(P) -> ok = file:write_file(P, <<"x">>), P.

%% -- a run, with the helper and the monitor stood in for --------------------------------------

run_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [fun runs/0] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/integrity_run"),
    _ = file:del_dir_r(Dir),
    ok = filelib:ensure_path(Dir),
    application:set_env(integrity, every_minutes, 0),
    application:set_env(integrity, baseline_file, filename:join(Dir, "baseline.term")),
    ok = meck:new(respond_helper, [no_link, passthrough]),
    meck:expect(respond_helper, call_once, fun(<<"file_states">>, _, _) -> {ok, #{<<"files">> => persistent_term:get({?MODULE, files})}} end),
    Mon = spawn(fun() -> receive stop -> ok end end),
    catch unregister(eagent_monitor),
    register(eagent_monitor, Mon),
    ok = meck:new(eagent_monitor, [non_strict, no_link]),
    meck:expect(eagent_monitor, raise, fun(I, K, F) -> {ok, #{id => K, inst => I, f => F}} end),
    {ok, P} = integrity:start_link(), unlink(P),
    {P, Mon}.

cleanup({P, Mon}) ->
    gen_server:stop(P),
    meck:unload([respond_helper, eagent_monitor]),
    Mon ! stop,
    [application:unset_env(integrity, K) || K <- [every_minutes, baseline_file]].

runs() ->
    persistent_term:put({?MODULE, files}, #{<<"/etc/passwd">> => st(<<"accounts">>, ?PASSWD)}),
    {ok, #{baseline_made := true, changes := [], files := 1, binaries := #{checked := _}}} = integrity:run(),
    ?assertEqual(0, meck:num_calls(eagent_monitor, raise, '_')),
    persistent_term:put({?MODULE, files}, #{<<"/etc/passwd">> => st(<<"accounts">>, <<?PASSWD/binary, "x:x:0:0::/:/bin/sh\n">>),
                                            <<"/etc/sudoers.d/x">> => st(<<"sudo">>, <<"x ALL=(ALL) NOPASSWD: ALL\n">>)}),
    {ok, #{baseline_made := false, changes := [_, _]}} = integrity:run(),
    [{<<"accounts">>, <<"integrity:/etc/passwd">>}, {<<"accounts">>, <<"integrity:/etc/sudoers.d/x">>}] =
        lists:sort([{I, K} || {_, {eagent_monitor, raise, [I, K, _]}, _} <- meck:history(eagent_monitor)]),
    %% once: the baseline moved on
    {ok, #{changes := []}} = integrity:run(),
    {ok, #{changes := []}} = integrity:last(),
    ?assertEqual(2, meck:num_calls(eagent_monitor, raise, '_')).
