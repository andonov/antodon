%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% collect_auth.erl — parsers for the authentication and account messages
%% Ubuntu writes to the journal: OpenSSH (sshd, and sshd-session from
%% OpenSSH 9.8 on), sudo, su, systemd-logind and shadow-utils (useradd,
%% usermod, userdel, groupadd, groupdel, gpasswd, passwd, chage, chpasswd).
%%
%%   {Type, Outcome, Fields} = collect_auth:parse(Identifier, Message)
%%
%% Type is an atom (below), Outcome success | failure | null, Fields a map
%% with atom keys: user, target_user, src_ip, src_port, method, invalid_user,
%% preauth, session, uid, gid, group, command, cwd, tty, attempts, reason, key.
%% A message no rule knows is {unknown, null, #{}}: kept raw and counted,
%% never dropped.
%%
%% Formats: OpenSSH 8.9p1 (22.04), 9.6p1 (24.04), 9.8+ (later releases:
%% sshd-session, PerSourcePenalties); sudo 1.9 (with or without TTY=,
%% long commands continued over several messages); pam_unix with
%% "uid=N" and the newer "(uid=N)" forms.
%%
%% Attacks on the host from the network, for blocking their source:
%%   openvpn   a packet without the server's tls-auth/tls-crypt key or a
%%             handshake that fails (scanners): vpn_handshake_failure
%%   postfix   SMTP logins that failed (SASL): mail_auth_failure
%%   dovecot   IMAP/POP3 logins that failed: mail_auth_failure
%%   kernel    the firewall's log of what its input policy drops (a LOG
%%             rule with the prefix "antodon-drop: ", see
%%             docs/blocking-attackers.md): firewall_drop, with dst_ip,
%%             proto, dst_port
-module(collect_auth).

-export([parse/2, identifiers/0]).

-type type() ::
    %% ssh
    ssh_auth_success | ssh_auth_failure | ssh_invalid_user | ssh_too_many_failures |
    ssh_pam_auth_failure | ssh_session_open | ssh_session_close | ssh_disconnect |
    ssh_conn_closed | ssh_negotiation_failed | ssh_no_ident | ssh_timeout | ssh_penalty |
    ssh_server_start | ssh_server_stop |
    %% sudo / su
    sudo_command | sudo_denied | sudo_auth_failure | sudo_continued |
    sudo_session_open | sudo_session_close |
    su_success | su_failure | su_auth_failure | su_session_open | su_session_close |
    %% logind
    login_session_new | login_session_logout | login_session_removed |
    %% attacks from the network (openvpn, the firewall's log)
    vpn_handshake_failure | firewall_drop | mail_auth_failure |
    %% accounts
    user_added | group_added | user_deleted | group_deleted | user_added_to_group |
    user_removed_from_group | group_members_set | password_changed | password_expiry_changed |
    user_locked | user_unlocked | user_changed |
    unknown.
-export_type([type/0]).

%% The journal identifiers these parsers read (SYSLOG_IDENTIFIER).
-spec identifiers() -> [binary()].
identifiers() ->
    [<<"sshd">>, <<"sshd-session">>, <<"sudo">>, <<"su">>, <<"systemd-logind">>,
     <<"useradd">>, <<"usermod">>, <<"userdel">>, <<"groupadd">>, <<"groupdel">>,
     <<"gpasswd">>, <<"passwd">>, <<"chage">>, <<"chpasswd">>,
     <<"openvpn">>, <<"kernel">>,
     <<"postfix/smtpd">>, <<"postfix/submission/smtpd">>, <<"postfix/smtps/smtpd">>, <<"dovecot">>].

-spec parse(binary(), binary()) -> {type(), success | failure | null, map()}.
parse(<<"sshd">>, M) -> first(M, ssh_rules());
parse(<<"sshd-session">>, M) -> first(M, ssh_rules());
parse(<<"sudo">>, M) -> first(M, sudo_rules());
parse(<<"su">>, M) -> first(M, su_rules());
parse(<<"systemd-logind">>, M) -> first(M, logind_rules());
parse(<<"openvpn">>, M) -> first(M, openvpn_rules());
parse(<<"postfix/", _/binary>>, M) -> first(M, postfix_rules());
parse(<<"dovecot">>, M) -> first(M, dovecot_rules());
%% only the firewall's own log lines: everything else the kernel says is not ours
parse(<<"kernel">>, <<"antodon-drop: ", _/binary>> = M) -> first(M, kernel_rules());
parse(<<"kernel">>, _) -> {unknown, null, #{}};
parse(Id, M) ->
    case lists:member(Id, [<<"useradd">>, <<"usermod">>, <<"userdel">>, <<"groupadd">>, <<"groupdel">>,
                           <<"gpasswd">>, <<"passwd">>, <<"chage">>, <<"chpasswd">>]) of
        true -> first(M, account_rules());
        false -> {unknown, null, #{}}
    end.

%% -- Rules --------------------------------------------------------------------
%% {Name, Regex, Type, Outcome, Captures}: the first match wins; Captures
%% name the regex groups in order (skip: ignore a group).

-define(IP, "([0-9a-fA-F:.]+(?:%[A-Za-z0-9_.-]+)?)").
-define(USER, "(\\S+)").
-define(NAME, "([^\\s(]+)").   %% a user name followed by "(uid=N)"

%% OpenVPN: "TLS Error: cannot locate HMAC in incoming packet from
%% [AF_INET]203.0.113.5:52296" (also tls-crypt unwrapping, packet
%% authentication; [AF_INET6] for IPv6, the port after the last colon), and
%% "[name/udp4:]203.0.113.5:52296 TLS Error: TLS handshake failed".
openvpn_rules() ->
    [{vpn_bad_packet,
      "^TLS Error: (cannot locate HMAC|tls-crypt unwrapping failed|incoming packet authentication failed)"
      ".*? from \\[AF_INET6?\\]([0-9a-fA-F:.]+):(\\d+)\\s*$",
      vpn_handshake_failure, failure, [reason, src_ip, src_port]},
     {vpn_handshake_failed,
      "^(?:\\S+/)?(?:udp[46]?:|tcp[46]?(?:-server)?:)?\\[?([0-9a-fA-F:.]+?)\\]?:(\\d+) TLS Error: (TLS handshake failed)",
      vpn_handshake_failure, failure, [src_ip, src_port, reason]}].

%% Postfix: "warning: unknown[203.0.113.5]: SASL LOGIN authentication failed:
%% UGFzc3dvcmQ6" (newer: "..., sasl_username=bob").
postfix_rules() ->
    [{postfix_sasl_failed,
      "^warning: [^\\[\\s]*\\[([0-9a-fA-F:.]+)\\]: SASL (\\S+) authentication failed(?:.*?sasl_username=([^,\\s]+))?",
      mail_auth_failure, failure, [src_ip, method, user]}].

%% Dovecot: "imap-login: Disconnected (auth failed, 1 attempts in 2 secs):
%% user=<bob>, method=PLAIN, rip=203.0.113.5, lip=..." and the newer "imap-login:
%% Login aborted: Connection closed (auth failed, 3 attempts in 12 secs)
%% (auth_failed): user=<bob>, method=PLAIN, rip=203.0.113.5, ...".
dovecot_rules() ->
    [{dovecot_auth_failed,
      "^(\\w+)-login: .*?\\(auth failed, (\\d+) attempts?.*?user=<([^>]*)>(?:, method=([^,\\s]+))?.*?rip=([0-9a-fA-F:.]+)",
      mail_auth_failure, failure, [protocol, attempts, user, method, src_ip]}].

%% The kernel's LOG target: "antodon-drop: IN=eth0 OUT= MAC=... SRC=203.0.113.5
%% DST=198.51.100.1 LEN=44 ... PROTO=TCP SPT=40000 DPT=3389 ..." (IPv6 alike).
kernel_rules() ->
    [{firewall_drop,
      "^antodon-drop: IN=(\\S*) OUT=\\S*.*? SRC=([0-9a-fA-F:.]+) DST=([0-9a-fA-F:.]+) .*?PROTO=(\\S+)"
      "(?: SPT=(\\d+) DPT=(\\d+))?",
      firewall_drop, failure, [in, src_ip, dst_ip, proto, src_port, dst_port]}].

ssh_rules() ->
    [{ssh_accepted,
      "^Accepted (\\S+) for " ?USER " from " ?IP " port (\\d+)(?: ssh2)?(?:: (\\S+ \\S+))?",
      ssh_auth_success, success, [method, user, src_ip, src_port, key]},
     {ssh_failed,
      "^Failed (\\S+) for (invalid user )?" ?USER " from " ?IP " port (\\d+)",
      ssh_auth_failure, failure, [method, invalid_user, user, src_ip, src_port]},
     {ssh_invalid_user,
      "^Invalid user ?(.*?) from " ?IP "(?: port (\\d+))?$",
      ssh_invalid_user, failure, [user, src_ip, src_port]},
     {ssh_max_auth,
      "^(?:error: )?maximum authentication attempts exceeded for (invalid user )?" ?USER " from " ?IP " port (\\d+)",
      ssh_too_many_failures, failure, [invalid_user, user, src_ip, src_port]},
     {ssh_too_many,
      "^Disconnecting (invalid |authenticating )?user " ?USER " " ?IP " port (\\d+): Too many authentication failures",
      ssh_too_many_failures, failure, [invalid_user, user, src_ip, src_port]},
     {ssh_pam_more,
      "^PAM (\\d+) more authentication failures?;.*rhost=(\\S*)\\s+user=(\\S+)",
      ssh_pam_auth_failure, failure, [attempts, src_ip, user]},
     {ssh_pam_fail,
      "^pam_unix\\(sshd:auth\\): authentication failure;.*rhost=(\\S*)(?:\\s+user=(\\S+))?",
      ssh_pam_auth_failure, failure, [src_ip, user]},
     {ssh_pam_check,
      "^pam_unix\\(sshd:auth\\): check pass; user unknown",
      ssh_pam_auth_failure, failure, []},
     {ssh_pam_open,
      "^pam_unix\\(sshd:session\\): session opened for user " ?NAME "\\(uid=(\\d+)\\)",
      ssh_session_open, success, [user, uid]},
     {ssh_pam_open_old,
      "^pam_unix\\(sshd:session\\): session opened for user " ?USER " by",
      ssh_session_open, success, [user]},
     {ssh_pam_close,
      "^pam_unix\\(sshd:session\\): session closed for user " ?USER,
      ssh_session_close, null, [user]},
     {ssh_disconnected_user,
      "^Disconnected from (invalid user |authenticating user |user )" ?USER " " ?IP " port (\\d+)",
      ssh_disconnect, null, [invalid_user, user, src_ip, src_port]},
     {ssh_disconnected,
      "^Disconnected from " ?IP " port (\\d+)",
      ssh_disconnect, null, [src_ip, src_port]},
     {ssh_received_disconnect,
      "^Received disconnect from " ?IP " port (\\d+):\\d+: ?(.*?)(?: \\[preauth\\])?$",
      ssh_disconnect, null, [src_ip, src_port, reason]},
     {ssh_closed_user,
      "^Connection closed by (invalid user |authenticating user )" ?USER " " ?IP " port (\\d+)",
      ssh_conn_closed, null, [invalid_user, user, src_ip, src_port]},
     {ssh_closed,
      "^Connection (?:closed|reset) by " ?IP " port (\\d+)",
      ssh_conn_closed, null, [src_ip, src_port]},
     {ssh_negotiate,
      "^Unable to negotiate with " ?IP " port (\\d+): (.*?)(?: \\[preauth\\])?$",
      ssh_negotiation_failed, failure, [src_ip, src_port, reason]},
     {ssh_kex,
      "^(?:kex_exchange_identification|banner exchange): (?:Connection from " ?IP " port (\\d+): )?(.*)$",
      ssh_no_ident, failure, [src_ip, src_port, reason]},
     {ssh_no_ident,
      "^Did not receive identification string from " ?IP "(?: port (\\d+))?",
      ssh_no_ident, failure, [src_ip, src_port]},
     {ssh_timeout,
      "^Timeout before authentication for (?:connection from )?" ?IP "(?: to \\S+)?(?: port (\\d+))?",
      ssh_timeout, failure, [src_ip, src_port]},
     {ssh_penalty_drop,
      "^drop connection #\\d+ from \\[" ?IP "\\]:(\\d+) on \\[\\S+\\]:\\d+ penalty: (.*)$",
      ssh_penalty, failure, [src_ip, src_port, reason]},
     {ssh_penalty_new,
      "^srclimit_penalise: ipv[46]: (?:new|extending) " ?IP "/\\d+ (?:deferred )?penalty of \\d+ seconds for (.*)$",
      ssh_penalty, failure, [src_ip, reason]},
     {ssh_listening,
      "^Server listening on \\S+ port (\\d+)",
      ssh_server_start, null, [src_port]},
     {ssh_signal,
      "^Received signal (\\d+); terminating",
      ssh_server_stop, null, [reason]}].

sudo_rules() ->
    [{sudo_continued,
      "^\\s*" ?USER " : \\(command continued\\) ?(.*)$",
      sudo_continued, null, [user, command]},
     {sudo_attempts,
      "^\\s*" ?USER " : (\\d+) incorrect password attempts? ;(?: TTY=(\\S+) ;)? PWD=(.*?) ; USER=(\\S+) ;(?: \\S+=\\S+ ;)* COMMAND=(.*)$",
      sudo_auth_failure, failure, [user, attempts, tty, cwd, target_user, command]},
     {sudo_denied,
      "^\\s*" ?USER " : (user NOT in sudoers|command not allowed|user NOT authorized on host|a password is required) ;(?: TTY=(\\S+) ;)? PWD=(.*?) ; USER=(\\S+) ;(?: \\S+=\\S+ ;)* COMMAND=(.*)$",
      sudo_denied, failure, [user, reason, tty, cwd, target_user, command]},
     {sudo_command,
      "^\\s*" ?USER " :(?: TTY=(\\S+) ;)? PWD=(.*?) ; USER=(\\S+) ;(?: \\S+=\\S+ ;)* COMMAND=(.*)$",
      sudo_command, success, [user, tty, cwd, target_user, command]},
     {sudo_pam_fail,
      "^pam_unix\\(sudo(?:-i)?:auth\\): authentication failure;.*?ruser=(\\S*)(?:.*\\suser=(\\S+))?",
      sudo_auth_failure, failure, [user, target_user]},
     {sudo_pam_noident,
      "^pam_unix\\(sudo(?:-i)?:auth\\): auth could not identify password for \\[([^\\]]+)\\]",
      sudo_auth_failure, failure, [user]},
     {sudo_pam_conv,
      "^pam_unix\\(sudo(?:-i)?:auth\\): conversation failed",
      sudo_auth_failure, failure, []},
     {sudo_pam_open,
      "^pam_unix\\(sudo(?:-i)?:session\\): session opened for user " ?NAME "(?:\\(uid=(\\d+)\\))? by ([^\\s(]*)(?:\\(uid=(\\d+)\\))?",
      sudo_session_open, success, [target_user, uid, user, skip]},
     {sudo_pam_close,
      "^pam_unix\\(sudo(?:-i)?:session\\): session closed for user " ?USER,
      sudo_session_close, null, [target_user]}].

su_rules() ->
    [{su_failed,
      "^FAILED SU \\(to " ?USER "\\) " ?USER " on (\\S+)",
      su_failure, failure, [target_user, user, tty]},
     {su_ok,
      "^(?:\\+ \\S+ )?\\(to " ?USER "\\) " ?USER " on (\\S+)",
      su_success, success, [target_user, user, tty]},
     {su_pam_fail,
      "^pam_unix\\(su(?:-l)?:auth\\): authentication failure;.*?ruser=(\\S*)(?:.*\\suser=(\\S+))?",
      su_auth_failure, failure, [user, target_user]},
     {su_pam_open,
      "^pam_unix\\(su(?:-l)?:session\\): session opened for user " ?NAME "(?:\\(uid=(\\d+)\\))? by ([^\\s(]*)(?:\\(uid=(\\d+)\\))?",
      su_session_open, success, [target_user, uid, user, skip]},
     {su_pam_close,
      "^pam_unix\\(su(?:-l)?:session\\): session closed for user " ?USER,
      su_session_close, null, [target_user]}].

logind_rules() ->
    [{login_new,
      "^New session (\\S+) of user (\\S+?)\\.?$",
      login_session_new, success, [session, user]},
     {login_logout,
      "^Session (\\S+) logged out\\.",
      login_session_logout, null, [session]},
     {login_removed,
      "^Removed session (\\S+)\\.",
      login_session_removed, null, [session]}].

account_rules() ->
    [{useradd,
      "^new user: name=([^,]+), UID=(\\d+)",
      user_added, success, [user, uid]},
     {groupadd_new,
      "^new group: name=([^,]+), GID=(\\d+)",
      group_added, success, [group, gid]},
     {groupadd,
      "^group added to /etc/g(?:roup|shadow): name=([^,]+)",
      group_added, success, [group]},
     {userdel,
      "^delete user '([^']+)'",
      user_deleted, success, [user]},
     {groupdel,
      "^(?:removed group|group) '([^']+)'(?: owned by '[^']+')?(?: removed)?",
      group_deleted, success, [group]},
     {usermod_add,
      "^add '([^']+)' to (?:shadow )?group '([^']+)'",
      user_added_to_group, success, [user, group]},
     {usermod_del,
      "^delete '([^']+)' from (?:shadow )?group '([^']+)'",
      user_removed_from_group, success, [user, group]},
     {gpasswd_add,
      "^user (\\S+) added by (\\S+) to group (\\S+)",
      user_added_to_group, success, [user, target_user, group]},
     {gpasswd_del,
      "^user (\\S+) removed by (\\S+) from group (\\S+)",
      user_removed_from_group, success, [user, target_user, group]},
     {gpasswd_set,
      "^members of group (\\S+) set by (\\S+) to (.*)$",
      group_members_set, success, [group, target_user, reason]},
     {usermod_lock,
      "^lock user '([^']+)' password",
      user_locked, success, [user]},
     {usermod_unlock,
      "^unlock user '([^']+)' password",
      user_unlocked, success, [user]},
     {usermod_change,
      "^change user '([^']+)' (.*)$",
      user_changed, success, [user, reason]},
     {passwd_changed,
      "^pam_unix\\((?:passwd|chpasswd):chauthtok\\): password changed for (\\S+)",
      password_changed, success, [user]},
     {chage,
      "^changed password expiry for (\\S+)",
      password_expiry_changed, success, [user]}].

%% -- Matching -----------------------------------------------------------------

first(M0, Rules) when is_binary(M0) ->
    M = utf8(M0),
    Preauth = binary:match(M, <<"[preauth]">>) =/= nomatch,
    match(M, Rules, Preauth);
first(_, _) ->
    {unknown, null, #{}}.

match(_M, [], _Preauth) ->
    {unknown, null, #{}};
match(M, [{Name, Src, Type, Outcome, Caps} | Rest], Preauth) ->
    case re:run(M, compiled(Name, Src), [{capture, all_but_first, binary}]) of
        {match, Groups} ->
            Fields = fields(Caps, Groups ++ lists:duplicate(max(0, length(Caps) - length(Groups)), <<>>)),
            {Type, Outcome, case Preauth of true -> Fields#{preauth => true}; false -> Fields end};
        nomatch ->
            match(M, Rest, Preauth)
    end.

fields(Caps, Groups) ->
    maps:from_list([{K, value(K, V)} || {K, V} <- lists:zip(Caps, lists:sublist(Groups, length(Caps))),
                                        K =/= skip, V =/= <<>>]).

value(K, V) when K =:= src_port; K =:= dst_port; K =:= uid; K =:= gid; K =:= attempts ->
    try binary_to_integer(V) catch _:_ -> V end;
value(invalid_user, _) -> true;
value(K, V) when K =:= src_ip; K =:= dst_ip -> canonical(strip_scope(V));
value(proto, V) -> string:lowercase(V);
value(_, V) -> string:trim(V, trailing).

%% An address in its one written form (the kernel writes IPv6 in full:
%% 2001:0db8:0000:...): one attacker, one key.
canonical(V) ->
    case inet:parse_strict_address(binary_to_list(V)) of
        {ok, A} -> list_to_binary(inet:ntoa(A));
        _ -> V
    end.

%% Journal text is not always valid UTF-8 (the unicode regexes need it):
%% such bytes are read as Latin-1, so nothing is refused.
utf8(B) ->
    case unicode:characters_to_binary(B) of
        U when is_binary(U) -> U;
        _ -> unicode:characters_to_binary(B, latin1)
    end.

strip_scope(V) ->
    case binary:split(V, <<"%">>) of [Ip | _] -> Ip; _ -> V end.

%% Regexes compiled once, kept in persistent_term.
compiled(Name, Src) ->
    Key = {?MODULE, Name},
    case persistent_term:get(Key, undefined) of
        undefined ->
            {ok, Re} = re:compile(Src, [unicode]),
            persistent_term:put(Key, Re),
            Re;
        Re -> Re
    end.
