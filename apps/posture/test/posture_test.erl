%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% posture_test.erl — a host's configuration as facts (netaudit's real
%% report from a production server, anonymised; sshd's settings with Include and Match, accounts,
%% groups, APT), the drift graded, and the cycle: the baseline made, a
%% drift raised and cleared once accepted, kept across a restart.
-module(posture_test).
-include_lib("eunit/include/eunit.hrl").

net() ->
    {ok, B} = file:read_file(filename:join([code:lib_dir(posture), "test", "fixtures", "netaudit.json"])),
    json:decode(B).

files() ->
    #{<<"/etc/ssh/sshd_config">> =>
          <<"Include /etc/ssh/sshd_config.d/*.conf\n# comment\nPort 22\nPermitRootLogin yes\n"
            "KbdInteractiveAuthentication no\nX11Forwarding yes\nMatch User backup\n  PasswordAuthentication yes\n">>,
      <<"/etc/ssh/sshd_config.d/50-cloud-init.conf">> => <<"PasswordAuthentication no\n">>,
      <<"/etc/ssh/sshd_config.d/60-hardening.conf">> => <<"PermitRootLogin=prohibit-password\n">>,
      <<"/etc/passwd">> => <<"root:x:0:0:root:/root:/bin/bash\ndaemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin\n"
                             "anto:x:1000:1000::/home/anto:/bin/bash\n_antodon:x:998:998::/var/lib/antodon:/usr/sbin/nologin\n">>,
      <<"/etc/group">> => <<"root:x:0:\nsudo:x:27:anto\ndocker:x:999:anto,deploy\nusers:x:100:anto\n">>}.

facts_test() ->
    F = posture_facts:facts(#{netaudit => net(), files => files(),
                              apt => [<<"APT::Periodic::Update-Package-Lists \"1\";\nAPT::Periodic::Unattended-Upgrade \"1\";\n">>]}),
    ?assertEqual(<<"exposed">>, maps:get(<<"port:v4:tcp/22">>, F)),
    ?assertEqual(<<"exposed">>, maps:get(<<"port:v4:udp/1194">>, F)),
    ?assertEqual(<<"coturn/coturn:4.6, network host">>, maps:get(<<"container:averato-stun">>, F)),
    ?assert(maps:is_key(<<"sysctl:net.ipv4.conf.all.rp_filter">>, F)),
    %% the first value wins, an Include in place, Match ends the global part
    ?assertEqual(<<"no">>, maps:get(<<"ssh:passwordauthentication">>, F)),
    ?assertEqual(<<"prohibit-password">>, maps:get(<<"ssh:permitrootlogin">>, F)),
    ?assertEqual(<<"yes">>, maps:get(<<"ssh:x11forwarding">>, F)),
    ?assertEqual(<<"no">>, maps:get(<<"ssh:permitemptypasswords">>, F)),       %% sshd's default
    %% accounts and the privileged groups
    ?assertEqual(<<"uid 0">>, maps:get(<<"account:uid0:root">>, F)),
    ?assertEqual(<<"/bin/bash">>, maps:get(<<"account:login:anto">>, F)),
    ?assertNot(maps:is_key(<<"account:login:_antodon">>, F)),
    [?assert(maps:is_key(K, F)) || K <- [<<"group:sudo:anto">>, <<"group:docker:deploy">>]],
    ?assertNot(maps:is_key(<<"group:users:anto">>, F)),
    ?assertEqual(<<"1">>, maps:get(<<"updates:unattended">>, F)),
    ?assertEqual(<<"unset">>, posture_facts:apt_periodic([])),
    %% the Docker socket
    #{<<"docker:socket">> := <<"0660 docker">>} =
        posture_facts:facts(#{docker_socket => #{mode => 8#140660, group => <<"docker">>}}),
    [#{severity := 5, component := <<"os-linux">>}] =
        posture_facts:diff(#{<<"docker:socket">> => <<"0660 docker">>}, #{<<"docker:socket">> => <<"0666 docker">>}),
    [#{severity := 2}] =
        posture_facts:diff(#{<<"docker:socket">> => <<"0666 docker">>}, #{<<"docker:socket">> => <<"0660 docker">>}).

diff_test() ->
    Base = #{<<"port:v4:tcp/22">> => <<"exposed">>, <<"ssh:permitrootlogin">> => <<"prohibit-password">>,
             <<"group:sudo:anto">> => <<"member">>, <<"updates:unattended">> => <<"1">>,
             <<"container:web">> => <<"nginx, network bridge">>, <<"account:uid0:root">> => <<"uid 0">>},
    Now = Base#{<<"port:v4:tcp/5432">> => <<"exposed">>, <<"ssh:permitrootlogin">> => <<"yes">>,
                <<"group:sudo:mallory">> => <<"member">>, <<"updates:unattended">> => <<"0">>,
                <<"container:web">> => <<"nginx, privileged, network bridge">>, <<"account:uid0:toor">> => <<"uid 0">>},
    D = maps:from_list([{K, {S, C}} || #{key := K, severity := S, component := C} <- posture_facts:diff(Base, Now)]),
    ?assertEqual(#{<<"port:v4:tcp/5432">> => {4, <<"firewall">>}, <<"ssh:permitrootlogin">> => {5, <<"ssh">>},
                   <<"group:sudo:mallory">> => {4, <<"accounts">>}, <<"updates:unattended">> => {3, <<"packages">>},
                   <<"container:web">> => {4, <<"firewall">>}, <<"account:uid0:toor">> => {5, <<"accounts">>}}, D),
    %% stricter: informational
    [#{severity := 1}] = posture_facts:diff(#{<<"ssh:passwordauthentication">> => <<"yes">>},
                                            #{<<"ssh:passwordauthentication">> => <<"no">>}),
    [] = posture_facts:diff(Base, Base).

%% -- the cycle ---------------------------------------------------------------------------------

cycle_test() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/posture_" ++ integer_to_list(erlang:unique_integer([positive]))),
    File = filename:join(Dir, "baseline.term"),
    Me = self(),
    put(src, files()),
    Src = fun() -> {ok, #{netaudit => none, files => persistent_term:get({?MODULE, files}), apt => []}} end,
    persistent_term:put({?MODULE, files}, files()),
    Start = fun() ->
                case whereis(posture) of undefined -> ok; Old -> gen_server:stop(Old) end,
                {ok, P} = posture:start_link(#{baseline_file => File, every_minutes => 0, sources => Src,
                                               raise => fun(K, D) -> Me ! {raised, K, maps:get(severity, D)} end,
                                               clear => fun(Open) -> Me ! {open, Open} end}),
                unlink(P)
            end,
    try
        Start(),
        %% the first run: the baseline, nothing raised
        {ok, #{drift := [], baseline_facts := N}} = posture:run(),
        ?assert(N > 10),
        receive {raised, _, _} -> error(raised_on_the_baseline) after 50 -> ok end,
        %% someone adds a sudo member and allows root's password logins
        F = files(),
        persistent_term:put({?MODULE, files},
                            F#{<<"/etc/group">> => <<"root:x:0:\nsudo:x:27:anto,mallory\ndocker:x:999:anto,deploy\n">>,
                               <<"/etc/ssh/sshd_config.d/60-hardening.conf">> => <<"PermitRootLogin yes\n">>}),
        {ok, #{drift := Dr}} = posture:run(),
        ?assertEqual([<<"group:sudo:mallory">>, <<"ssh:permitrootlogin">>], lists:sort([K || #{key := K} <- Dr])),
        receive {raised, <<"posture:group:sudo:mallory">>, 4} -> ok after 1000 -> error(no_finding) end,
        receive {raised, <<"posture:ssh:permitrootlogin">>, 5} -> ok after 1000 -> error(no_finding) end,
        %% a restart: the baseline is kept, the drift still seen
        Start(),
        {ok, #{drift := [_, _]}} = posture:run(),
        %% the owner accepts one; the other stays open
        {error, <<"no such fact: nope">>} = posture:accept([<<"nope">>], <<"Anto">>),
        {ok, #{accepted := [<<"group:sudo:mallory">>], drift := [#{key := <<"ssh:permitrootlogin">>}]}} =
            posture:accept([<<"group:sudo:mallory">>], <<"Anto">>),
        flush(),
        {ok, #{drift := [_]}} = posture:run(),
        receive {open, [<<"posture:ssh:permitrootlogin">>]} -> ok after 1000 -> error(not_cleared) end,
        %% and all of it
        {ok, #{drift := []}} = posture:accept(all, <<"Anto">>)
    after
        catch gen_server:stop(posture),
        persistent_term:erase({?MODULE, files}),
        file:del_dir_r(Dir)
    end.

flush() -> receive _ -> flush() after 0 -> ok end.
