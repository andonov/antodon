%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% posture_perms_test.erl — the permissions policy: what is wrong now
%% (shadow readable, sudoers or cron writable, a host key readable, an
%% authorized_keys of another user, root's PATH writable, a container
%% engine's socket open to all); the scan of a tree; new kinds of fact join
%% the baseline as they are.
-module(posture_perms_test).
-include_lib("eunit/include/eunit.hrl").

names() -> #{uid => #{0 => <<"root">>, 1000 => <<"anto">>, 1001 => <<"mallory">>},
             gid => #{0 => <<"root">>, 42 => <<"shadow">>, 988 => <<"docker">>}}.

st(Mode, Uid, Gid) -> st(Mode, Uid, Gid, regular).
st(Mode, Uid, Gid, Type) -> #{mode => Mode, uid => Uid, gid => Gid, type => Type}.

v(Stats) -> v(Stats, names()).
v(Stats, Names) -> lists:sort([{P, S} || #{path := P, severity := S} <- posture_perms:check(Stats, Names)]).

policy_test() ->
    %% as a fresh Ubuntu has them: nothing
    Good = #{<<"/etc/shadow">> => st(8#640, 0, 42), <<"/etc/passwd">> => st(8#644, 0, 0),
             <<"/etc/sudoers">> => st(8#440, 0, 0), <<"/etc/sudoers.d/90-cloud">> => st(8#440, 0, 0),
             <<"/etc/ssh/ssh_host_ed25519_key">> => st(8#600, 0, 0), <<"/etc/ssh/ssh_host_ed25519_key.pub">> => st(8#644, 0, 0),
             <<"/etc/ssh/sshd_config">> => st(8#644, 0, 0), <<"/root/.ssh/authorized_keys">> => st(8#600, 0, 0),
             <<"/home/anto/.ssh/authorized_keys">> => st(8#600, 1000, 1000), <<"/etc/crontab">> => st(8#644, 0, 0),
             <<"/var/spool/cron/crontabs/anto">> => st(8#600, 1000, 0),
             <<"/etc/systemd/system/x.service">> => st(8#644, 0, 0), <<"/usr/bin">> => st(8#755, 0, 0, directory),
             <<"/root">> => st(8#700, 0, 0, directory), <<"/var/run/docker.sock">> => st(8#660, 0, 988, socket),
             <<"/etc/antodon/cli.token">> => st(8#640, 0, 998), <<"/etc/alternatives">> => st(8#777, 0, 0, symlink)},
    ?assertEqual([], v(Good)),
    Bad = Good#{<<"/etc/shadow">> => st(8#644, 0, 42), <<"/etc/sudoers.d/90-cloud">> => st(8#666, 0, 0),
                <<"/etc/ssh/ssh_host_ed25519_key">> => st(8#644, 0, 0),
                <<"/home/anto/.ssh/authorized_keys">> => st(8#600, 1001, 1001),
                <<"/etc/crontab">> => st(8#664, 0, 0), <<"/usr/bin">> => st(8#777, 0, 0, directory),
                <<"/root">> => st(8#755, 0, 0, directory), <<"/var/run/docker.sock">> => st(8#666, 0, 988, socket),
                <<"/etc/antodon/cli.token">> => st(8#644, 0, 998)},
    ?assertEqual([{<<"/etc/antodon/cli.token">>, 4}, {<<"/etc/crontab">>, 5}, {<<"/etc/shadow">>, 5},
                  {<<"/etc/ssh/ssh_host_ed25519_key">>, 4}, {<<"/etc/sudoers.d/90-cloud">>, 5},
                  {<<"/home/anto/.ssh/authorized_keys">>, 4}, {<<"/root">>, 3}, {<<"/usr/bin">>, 5},
                  {<<"/var/run/docker.sock">>, 5}], v(Bad)),
    [#{title := <<"Password hashes readable by others: /etc/shadow">>, detail := <<"/etc/shadow is 0644 root:shadow. ", _/binary>>}] =
        posture_perms:check(#{<<"/etc/shadow">> => st(8#644, 0, 42)}, names()),
    %% a sticky world-writable directory (like /tmp) is not a writable system directory
    ?assertEqual([], v(#{<<"/var/spool/cron">> => st(8#1777, 0, 0, directory)})),
    %% Antodon's state: its service user's, as the package makes it (found on the
    %% first install: it was called "not owned by root")
    ?assertEqual([], v(#{<<"/var/lib/antodon">> => st(8#750, 998, 998, directory)},
                       #{uid => #{998 => <<"_antodon">>}, gid => #{998 => <<"_antodon">>}})),
    ?assertEqual([{<<"/var/lib/antodon">>, 4}], v(#{<<"/var/lib/antodon">> => st(8#750, 1001, 998, directory)})),
    %% /etc/sudoers.d, a directory: Ubuntu's 0755 is fine, writable by others is not
    ?assertEqual([], v(#{<<"/etc/sudoers.d">> => st(8#755, 0, 0, directory)})),
    ?assertEqual([{<<"/etc/sudoers.d">>, 5}], v(#{<<"/etc/sudoers.d">> => st(8#777, 0, 0, directory)})).

scan_test() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/scan_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(filename:join(Dir, "bin")),
    [ok = file:write_file(filename:join(Dir, F), <<"x">>) || F <- ["bin/su", "bin/ls", "bin/open", "conf"]],
    ok = file:change_mode(filename:join(Dir, "bin/su"), 8#4755),
    ok = file:change_mode(filename:join(Dir, "bin/open"), 8#777),
    ok = file:make_symlink("/etc/passwd", filename:join(Dir, "link")),
    try
        #{suid := [{Su, <<"setuid">>, _}], writable := [Wr]} = posture:scan([Dir]),
        ?assertEqual(list_to_binary(filename:join(Dir, "bin/su")), Su),
        ?assertEqual(list_to_binary(filename:join(Dir, "bin/open")), Wr),
        %% the facts: a new setuid program is drift
        #{<<"suid:/usr/bin/su">> := <<"setuid uid 0">>} = posture_facts:facts(#{suid => [{<<"/usr/bin/su">>, <<"setuid">>, 0}]}),
        [#{severity := 4, title := <<"A new setuid program: /usr/bin/pwn">>}] =
            posture_facts:diff(#{}, #{<<"suid:/usr/bin/pwn">> => <<"setuid uid 0">>}),
        [#{severity := 5}] = posture_perms:scan_findings([<<"/usr/bin/open">>]),
        %% an application's files come together
        [#{path := <<"/opt/app">>, severity := 4, title := <<"2 file(s) anyone may write in /opt/app">>}] =
            posture_perms:scan_findings([<<"/opt/app/a/x.png">>, <<"/opt/app/b.txt">>])
    after file:del_dir_r(Dir)
    end.

new_kinds_test() ->
    Base = #{<<"ssh:port">> => <<"22">>},
    Now = #{<<"ssh:port">> => <<"2222">>, <<"suid:/usr/bin/su">> => <<"setuid uid 0">>},
    %% the first scan's programs join as they are; a known kind's change does not
    ?assertEqual(#{<<"ssh:port">> => <<"22">>, <<"suid:/usr/bin/su">> => <<"setuid uid 0">>}, posture:new_kinds(Base, Now)),
    [#{key := <<"ssh:port">>}] = posture_facts:diff(posture:new_kinds(Base, Now), Now).
