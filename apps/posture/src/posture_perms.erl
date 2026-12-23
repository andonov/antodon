%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% posture_perms.erl — the permissions of the files, directories and sockets
%% an attacker uses, against a policy (pure; posture reads them and raises).
%%
%% Unlike the baseline (posture_facts: what changed), this says what is
%% wrong now, whatever it was before: /etc/shadow readable by others, a
%% sudoers file or a cron job anyone can write, root's PATH writable, an SSH
%% host key others can read, the Docker socket open to all. check/2 takes
%% #{Path => #{mode, uid, gid, type}} and the names of uids and gids, and
%% gives [#{path, severity, component, title, detail}].
%%
%% scan_findings/1 judges what a scan of the system's trees found: files
%% anyone may write, one finding per directory two levels down (/opt/<app>,
%% /usr/<dir>, /etc/<dir>: an application's files come together), 5 when
%% one is in a directory of programs, else 4. New setuid/setgid programs are the baseline's
%% (posture_facts: suid:<path>).
-module(posture_perms).

-export([check/2, scan_findings/1, dirs/0, sockets/0, bad/2]).

-define(R_OTHER, 8#004).
-define(W_OTHER, 8#002).
-define(ANY_OTHER, 8#007).
-define(W_GROUP_OTHER, 8#022).

%% Directories whose permissions matter: what is in them runs as root, or
%% configures what does. (Not /tmp: the node's is private to it.)
dirs() ->
    ["/", "/etc", "/etc/ssh", "/etc/ssh/sshd_config.d", "/etc/sudoers.d", "/etc/cron.d", "/etc/cron.hourly",
     "/etc/cron.daily", "/etc/cron.weekly", "/etc/cron.monthly", "/etc/systemd/system", "/etc/pam.d",
     "/etc/profile.d", "/etc/ld.so.conf.d", "/etc/apt/sources.list.d", "/etc/apt/apt.conf.d", "/etc/antodon",
     "/boot", "/usr", "/usr/bin", "/usr/sbin", "/usr/lib", "/usr/libexec", "/usr/local", "/usr/local/bin",
     "/usr/local/sbin", "/usr/local/lib", "/var/spool/cron", "/var/lib/antodon", "/root"].

%% Sockets that give whoever may write them root's power.
sockets() ->
    ["/var/run/docker.sock", "/run/containerd/containerd.sock", "/run/podman/podman.sock", "/run/crio/crio.sock",
     "/run/libvirt/libvirt-sock", "/run/k3s/containerd/containerd.sock"].

%% Stats: #{Path => #{mode, uid, gid, type (regular | directory | symlink | other)}};
%% Names: #{uid => #{Uid => Name}, gid => #{Gid => Name}}.
-spec check(map(), map()) -> [map()].
check(Stats, Names) ->
    lists:sort([V || {P, St} <- maps:to_list(Stats), maps:get(type, St, regular) =/= symlink,
                     V <- bad(P, St#{names => Names})]).

%% The violations of one path (pure).
-spec bad(binary(), map()) -> [map()].
bad(P, #{mode := M0} = St) ->
    M = M0 band 8#7777,
    Owner = name(uid, maps:get(uid, St, -1), St),
    Group = name(gid, maps:get(gid, St, -1), St),
    Show = iolist_to_binary([io_lib:format("~4.8.0B", [M]), <<" ">>, Owner, <<":">>, Group]),
    Rules = rules(P, St),
    [#{path => P, severity => Sev, component => Comp, title => <<Title/binary, ": ", P/binary>>,
       detail => iolist_to_binary([P, <<" is ">>, Show, <<". ">>, Why])}
     || {Test, Sev, Comp, Title, Why} <- Rules, Test(M, Owner, Group)];
bad(_, _) -> [].

name(K, Id, St) ->
    case maps:find(Id, maps:get(K, maps:get(names, St, #{}), #{})) of
        {ok, N} -> N;
        error -> integer_to_binary(Id)
    end.

other(Bits) -> fun(M, _, _) -> M band Bits =/= 0 end.
not_root() -> fun(_, O, _) -> O =/= <<"root">> end.
gw_or_ow() -> other(?W_GROUP_OTHER).

rules(<<"/etc/shadow">>, _) -> shadow();
rules(<<"/etc/gshadow">>, _) -> shadow();
rules(P, _) when P =:= <<"/etc/passwd">>; P =:= <<"/etc/group">> ->
    [{gw_or_ow(), 5, <<"accounts">>, <<"Account database writable by others">>,
      <<"Whoever may write it can add an account with root's uid 0.">>},
     {not_root(), 5, <<"accounts">>, <<"Account database not owned by root">>, <<"Its owner can change every account.">>}];
rules(<<"/etc/sudoers", _/binary>> = P, #{type := directory}) -> dir(P);
rules(<<"/etc/sudoers", _/binary>>, _) ->
    [{other(?ANY_OTHER bor 8#020), 5, <<"accounts">>, <<"sudo rules open to others">>,
      <<"sudo's rules must be root's only (0440): whoever may write them is root.">>},
     {not_root(), 5, <<"accounts">>, <<"sudo rules not owned by root">>, <<"Their owner decides who is root.">>}];
rules(<<"/etc/ssh/ssh_host_", _/binary>> = P, _) ->
    case binary:longest_common_suffix([P, <<".pub">>]) of
        4 -> [{gw_or_ow(), 4, <<"ssh">>, <<"SSH host public key writable by others">>,
               <<"A changed host key breaks every client's trust in this server.">>}];
        _ -> [{other(?ANY_OTHER), 4, <<"ssh">>, <<"SSH host private key readable by others">>,
               <<"With it anyone can pose as this server (0600, or 0640 with group ssh_keys).">>},
              {other(8#020), 4, <<"ssh">>, <<"SSH host private key writable by its group">>, <<"It must be root's only.">>}]
    end;
rules(<<"/etc/ssh/", _/binary>>, _) -> config(5, <<"ssh">>, <<"sshd's settings">>);
rules(P, St) when is_binary(P) ->
    case authorized(P) of
        {yes, User} ->
            [{gw_or_ow(), 5, <<"ssh">>, <<"SSH authorized_keys writable by others">>,
              <<"Whoever may write it can log in as its user.">>},
             {fun(_, O, _) -> O =/= User andalso O =/= <<"root">> end, 4, <<"ssh">>, <<"SSH authorized_keys owned by another user">>,
              <<"Its owner decides who logs in as its user.">>}];
        no -> other_rules(P, St)
    end.

other_rules(<<"/var/spool/cron/crontabs/", User/binary>>, _) ->
    [{other(?ANY_OTHER), 4, <<"os-linux">>, <<"A user's crontab open to others">>, <<"A crontab is its user's only (0600).">>},
     {fun(_, O, _) -> O =/= User andalso O =/= <<"root">> end, 5, <<"os-linux">>, <<"A crontab owned by another user">>,
      <<"Its owner runs commands as the crontab's user.">>}];
other_rules(<<"/etc/cron", _/binary>>, _) -> config(5, <<"os-linux">>, <<"What cron runs">>);
other_rules(<<"/etc/systemd/system", _/binary>> = P, #{type := directory}) -> dir(P);
other_rules(<<"/etc/systemd/system", _/binary>>, _) -> config(5, <<"os-linux">>, <<"A service unit">>);
other_rules(<<"/etc/ld.so", _/binary>>, _) -> config(5, <<"os-linux">>, <<"The program loader's settings">>);
other_rules(<<"/etc/pam.d", _/binary>>, _) -> config(5, <<"accounts">>, <<"Login rules (PAM)">>);
other_rules(<<"/etc/security/", _/binary>>, _) -> config(5, <<"accounts">>, <<"Login rules (PAM)">>);
other_rules(P, _) when P =:= <<"/etc/profile">>; P =:= <<"/etc/bash.bashrc">>; P =:= <<"/etc/environment">>;
                       P =:= <<"/etc/rc.local">>; P =:= <<"/root/.bashrc">>; P =:= <<"/root/.profile">> ->
    config(5, <<"os-linux">>, <<"What every login runs">>);
other_rules(<<"/etc/profile.d", _/binary>>, _) -> config(5, <<"os-linux">>, <<"What every login runs">>);
other_rules(<<"/etc/update-motd.d", _/binary>>, _) -> config(5, <<"os-linux">>, <<"What every login runs">>);
other_rules(<<"/etc/antodon/cli.token">>, _) ->
    [{other(?ANY_OTHER), 4, <<"os-linux">>, <<"Antodon's operator token readable by others">>,
      <<"It is the node's API with the operator's power (0640 root:_antodon).">>},
     {gw_or_ow(), 4, <<"os-linux">>, <<"Antodon's operator token writable by others">>, <<"It must be root's only.">>}];
other_rules(<<"/etc/antodon", _/binary>>, _) -> config(4, <<"os-linux">>, <<"Antodon's settings">>);
other_rules(P, _) when P =:= <<"/etc/nsswitch.conf">>; P =:= <<"/etc/hosts">>; P =:= <<"/etc/hosts.allow">>;
                       P =:= <<"/etc/hosts.deny">> ->
    config(4, <<"network">>, <<"Name resolution or access rules">>);
other_rules(<<"/etc/iptables/", _/binary>>, _) -> config(5, <<"firewall">>, <<"The firewall's saved rules">>);
other_rules(<<"/etc/nftables.conf">>, _) -> config(5, <<"firewall">>, <<"The firewall's saved rules">>);
other_rules(<<"/etc/ufw/", _/binary>>, _) -> config(5, <<"firewall">>, <<"The firewall's saved rules">>);
other_rules(<<"/etc/default/ufw">>, _) -> config(5, <<"firewall">>, <<"The firewall's saved rules">>);
other_rules(P, #{type := socket}) ->
    [{other(?W_OTHER), 5, <<"os-linux">>, <<"A container engine's socket writable by anyone">>,
      <<P/binary, " controls containers: whoever may write it is root (it was so on a production server once; "
        "the engine's own setting is 0660 with its group).">>}];
%% Antodon's own state: its service user's (the node writes it), never others'
other_rules(<<"/var/lib/antodon">>, #{type := directory}) ->
    [{gw_or_ow(), 5, <<"os-linux">>, <<"Antodon's state writable by others">>,
      <<"Whoever may write it can change what Antodon remembers and decides (0750 _antodon).">>},
     {fun(_, O, _) -> O =/= <<"root">> andalso O =/= <<"_antodon">> end, 4, <<"os-linux">>,
      <<"Antodon's state owned by another user">>, <<"It is the service user's (_antodon) or root's.">>}];
other_rules(<<"/root">>, #{type := directory}) ->
    [{other(?ANY_OTHER), 3, <<"accounts">>, <<"root's home open to others">>, <<"root's files are root's (0700).">>},
     {gw_or_ow(), 5, <<"accounts">>, <<"root's home writable by others">>, <<"Whoever may write it runs code as root.">>}];
other_rules(P, #{type := directory}) -> dir(P);
other_rules(_, _) -> [].

shadow() ->
    [{other(?ANY_OTHER), 5, <<"accounts">>, <<"Password hashes readable by others">>,
      <<"Anyone can try to crack every password offline (0640 root:shadow).">>},
     {other(8#020), 5, <<"accounts">>, <<"Password hashes writable by their group">>, <<"Whoever may write it sets any password.">>},
     {not_root(), 5, <<"accounts">>, <<"Password hashes not owned by root">>, <<"Their owner sets any password.">>}].

config(Sev, Comp, What) ->
    [{gw_or_ow(), Sev, Comp, <<What/binary, " writable by others">>,
      <<"Only root may write what root runs or reads to decide (no group or other write).">>},
     {not_root(), 4, Comp, <<What/binary, " not owned by root">>, <<"Its owner can change it.">>}].

dir(P) ->
    [{fun(M, _, _) -> M band ?W_GROUP_OTHER =/= 0 andalso M band 8#1000 =:= 0 end, 5, <<"os-linux">>,
      <<"A system directory writable by others">>,
      <<"Whoever may write in ", P/binary, " can replace what root runs or reads from it.">>},
     {not_root(), 4, <<"os-linux">>, <<"A system directory not owned by root">>, <<"Its owner can change what is in it.">>}].

authorized(<<"/root/.ssh/authorized_keys", _/binary>>) -> {yes, <<"root">>};
authorized(<<"/home/", Rest/binary>>) ->
    case binary:split(Rest, <<"/">>, [global]) of
        [User, <<".ssh">>, <<"authorized_keys", _/binary>>] -> {yes, User};
        _ -> no
    end;
authorized(_) -> no.

%% A scan's world-writable files, grouped by directory (not symlinks,
%% sockets or sticky directories).
-spec scan_findings([binary()]) -> [map()].
scan_findings(Writable) ->
    Groups = maps:groups_from_list(fun group/1, lists:sort(Writable)),
    [#{path => G, severity => case lists:any(fun program/1, Ps) of true -> 5; false -> 4 end,
       component => <<"os-linux">>,
       title => iolist_to_binary([integer_to_binary(length(Ps)), <<" file(s) anyone may write in ">>, G]),
       detail => iolist_to_binary([<<"Any user or process on this host may write these; in a system tree only root writes: ">>,
                                   lists:join(<<", ">>, lists:sublist(Ps, 10)),
                                   case length(Ps) > 10 of true -> [<<" and ">>, integer_to_binary(length(Ps) - 10), <<" more">>];
                                                           false -> <<>> end,
                                   <<". Fix: sudo chmod o-w on them (find ">>, G, <<" -perm -o+w ! -type l).">>])}
     || {G, Ps} <- lists:sort(maps:to_list(Groups))].

%% /opt/<app>, /usr/<dir>, /etc/<dir>: the first two levels
group(P) ->
    case binary:split(P, <<"/">>, [global]) of
        [<<>>, A, B, _ | _] -> <<"/", A/binary, "/", B/binary>>;
        _ -> P
    end.

program(P) ->
    lists:any(fun(D) -> binary:longest_common_prefix([P, D]) =:= byte_size(D) end,
              [<<"/usr/bin/">>, <<"/usr/sbin/">>, <<"/usr/local/bin/">>, <<"/usr/local/sbin/">>, <<"/bin/">>, <<"/sbin/">>]).
