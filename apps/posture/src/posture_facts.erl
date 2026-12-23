%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% posture_facts.erl — a host's configuration as facts, and the drift
%% between two sets of them (pure; posture keeps the baseline and raises).
%%
%% facts/1 takes the sources and gives #{Key => Value}:
%%   port:<v4|v6>:<proto>/<port>  a listening port and what the firewall makes
%%                                 of it from the internet (netaudit:
%%                                 exposed, filtered, ...)
%%   container:<name>             image, privileged, network, published ports
%%   sysctl:<name>                the kernel's network settings netaudit reads
%%   ssh:<option>                 sshd's effective setting (the global part:
%%                                 the first value wins, Include read in
%%                                 place, a Match block ends it; sshd's
%%                                 default when unset)
%%   account:uid0:<name>          an account with uid 0
%%   account:login:<name>         an account with a login shell (its shell)
%%   group:<sudo|admin|wheel|docker>:<name>   a member (docker's is root's power)
%%   updates:unattended           APT::Periodic::Unattended-Upgrade (0, 1, unset)
%%   suid:<path>                  a setuid or setgid program ("setuid uid 0"),
%%                                 from posture's scan of the system's trees
%%   docker:socket                the Docker socket's mode and group ("0660
%%                                 docker"): writable by anyone is root for
%%                                 anyone (a production server had it at 0666 by hand)
%%
%% diff/2 gives each fact added, removed or changed, with a severity by how
%% much it weakens the host (a new uid 0 account, root's SSH login with a
%% password, empty passwords: 5; a newly exposed port, password logins, a new
%% sudo or docker member, a privileged container: 4; a new container or
%% login account, automatic updates off: 3; others 2; what makes the host
%% stricter: 1), its component and its words.
-module(posture_facts).

-export([facts/1, diff/2, sshd/2, passwd/1, groups/1, apt_periodic/1]).

-define(SSH_OPTIONS, [<<"permitrootlogin">>, <<"passwordauthentication">>, <<"permitemptypasswords">>,
                      <<"kbdinteractiveauthentication">>, <<"challengeresponseauthentication">>,
                      <<"pubkeyauthentication">>, <<"port">>, <<"listenaddress">>, <<"x11forwarding">>,
                      <<"allowtcpforwarding">>, <<"permittunnel">>, <<"gatewayports">>, <<"allowusers">>,
                      <<"allowgroups">>, <<"denyusers">>, <<"maxauthtries">>, <<"usepam">>]).
%% sshd's defaults (OpenSSH 8.9-9.x) where the file says nothing
-define(SSH_DEFAULTS, #{<<"permitrootlogin">> => <<"prohibit-password">>, <<"passwordauthentication">> => <<"yes">>,
                        <<"permitemptypasswords">> => <<"no">>, <<"kbdinteractiveauthentication">> => <<"yes">>,
                        <<"pubkeyauthentication">> => <<"yes">>, <<"port">> => <<"22">>,
                        <<"x11forwarding">> => <<"no">>, <<"allowtcpforwarding">> => <<"yes">>,
                        <<"permittunnel">> => <<"no">>, <<"gatewayports">> => <<"no">>,
                        <<"maxauthtries">> => <<"6">>, <<"usepam">> => <<"no">>}).
-define(PRIV_GROUPS, [<<"sudo">>, <<"admin">>, <<"wheel">>, <<"docker">>]).

%% Sources: #{netaudit => Report | none, files => #{Path => Content} (the
%% helper's file_states contents), apt => [Content]}.
-spec facts(map()) -> map().
facts(Src) ->
    Files = maps:get(files, Src, #{}),
    lists:foldl(fun maps:merge/2, #{},
                [net(maps:get(netaudit, Src, none)), ssh(Files), accounts(Files), updates(maps:get(apt, Src, [])),
                 docker(maps:get(docker_socket, Src, none)), suid(maps:get(suid, Src, []))]).

%% the setuid/setgid programs a scan found: [{Path, Which, Uid}]
suid(L) ->
    maps:from_list([{<<"suid:", P/binary>>, iolist_to_binary([W, <<" uid ">>, integer_to_binary(Uid)])} || {P, W, Uid} <- L]).

docker(#{mode := M, group := G}) ->
    #{<<"docker:socket">> => iolist_to_binary([io_lib:format("~4.8.0B", [M band 8#7777]), <<" ">>, G])};
docker(_) -> #{}.

%% -- the network (netaudit's report) -----------------------------------------------------

net(#{} = R) ->
    Ports = [{<<"port:", (b(F))/binary, ":", (b(P))/binary, "/", (integer_to_binary(N))/binary>>, b(St)}
             || #{<<"family">> := F, <<"proto">> := P, <<"port">> := N, <<"status">> := St} <- get(<<"exposures">>, R, [])],
    Cs = [{<<"container:", N/binary>>,
           iolist_to_binary([b(maps:get(<<"image">>, C, <<"?">>)),
                             case maps:get(<<"privileged">>, C, false) of true -> <<", privileged">>; _ -> <<>> end,
                             <<", network ">>, b(maps:get(<<"network_mode">>, C, <<"?">>)),
                             case maps:get(<<"ports">>, C, []) of
                                 [] -> <<>>;
                                 Ps -> [<<", ports ">>, lists:join(<<" ">>, lists:usort([port(X) || X <- Ps]))]
                             end])}
          || #{<<"name">> := N} = C <- get(<<"containers">>, R, [])],
    Sys = [{<<"sysctl:", K/binary>>, b(V)} || {K, V} <- maps:to_list(get(<<"sysctl">>, R, #{})), V =/= null],
    maps:from_list(Ports ++ Cs ++ Sys);
net(_) -> #{}.

port(#{<<"host_port">> := H} = P) -> iolist_to_binary([b(H), <<"/">>, b(maps:get(<<"proto">>, P, <<"tcp">>))]);
port(X) -> b(X).

get(K, M, D) -> case maps:get(K, M, D) of null -> D; V -> V end.

%% -- SSH ---------------------------------------------------------------------------------

ssh(Files) ->
    case maps:find(<<"/etc/ssh/sshd_config">>, Files) of
        {ok, Main} when is_binary(Main) ->
            Set = sshd(Main, Files),
            maps:from_list([{<<"ssh:", O/binary>>, maps:get(O, Set, maps:get(O, ?SSH_DEFAULTS, <<"unset">>))}
                            || O <- ?SSH_OPTIONS]);
        _ -> #{}
    end.

%% sshd's global settings: #{option (lowercase) => value}, the first wins;
%% "Include" read in place (Files: path => content; a relative path is under
%% /etc/ssh, a "*" matches within the name); "Match" ends the global part.
-spec sshd(binary(), map()) -> map().
sshd(Main, Files) ->
    {Set, _} = sshd_lines(lines(Main), Files, #{}, 0),
    Set.

sshd_lines(_, _, Set, Depth) when Depth > 4 -> {Set, stop};
sshd_lines([], _, Set, _) -> {Set, go};
sshd_lines([L | Ls], Files, Set, Depth) ->
    case directive(L) of
        none -> sshd_lines(Ls, Files, Set, Depth);
        {<<"match">>, _} -> {Set, stop};
        {<<"include">>, Pats} ->
            Paths = lists:sort([P || Pat <- binary:split(Pats, [<<" ">>, <<"\t">>], [global, trim_all]),
                                     P <- included(Pat, Files)]),
            case lists:foldl(fun(_, {S, stop}) -> {S, stop};
                                (P, {S, go}) -> sshd_lines(lines(maps:get(P, Files)), Files, S, Depth + 1)
                             end, {Set, go}, Paths) of
                {S1, stop} -> {S1, stop};
                {S1, go} -> sshd_lines(Ls, Files, S1, Depth)
            end;
        {K, V} ->
            sshd_lines(Ls, Files, case maps:is_key(K, Set) of true -> Set; false -> Set#{K => V} end, Depth)
    end.

included(Pat0, Files) ->
    Pat = case Pat0 of <<"/", _/binary>> -> Pat0; _ -> <<"/etc/ssh/", Pat0/binary>> end,
    Re = <<"^", (re_glob(Pat))/binary, "$">>,
    [P || P <- maps:keys(Files), is_binary(maps:get(P, Files)), re:run(P, Re) =/= nomatch].

re_glob(Pat) ->
    iolist_to_binary([case C of $* -> <<"[^/]*">>; $? -> <<"[^/]">>; _ -> re_escape(C) end || <<C>> <= Pat]).

re_escape(C) when (C >= $a andalso C =< $z); (C >= $A andalso C =< $Z); (C >= $0 andalso C =< $9); C =:= $/; C =:= $_; C =:= $- ->
    <<C>>;
re_escape(C) -> <<"\\", C>>.

directive(L0) ->
    L = string:trim(L0),
    case L of
        <<>> -> none;
        <<"#", _/binary>> -> none;
        _ ->
            case re:run(L, <<"^(\\S+)(?:\\s*=\\s*|\\s+)(.*)$">>, [{capture, all_but_first, binary}]) of
                {match, [K, V]} -> {string:lowercase(K), string:trim(V)};
                _ -> none
            end
    end.

lines(B) when is_binary(B) -> binary:split(B, <<"\n">>, [global]);
lines(_) -> [].

%% -- accounts ------------------------------------------------------------------------------

accounts(Files) ->
    P = case maps:get(<<"/etc/passwd">>, Files, undefined) of B when is_binary(B) -> passwd(B); _ -> [] end,
    G = case maps:get(<<"/etc/group">>, Files, undefined) of B2 when is_binary(B2) -> groups(B2); _ -> #{} end,
    Uid0 = [{<<"account:uid0:", N/binary>>, <<"uid 0">>} || #{name := N, uid := 0} <- P],
    Login = [{<<"account:login:", N/binary>>, Sh} || #{name := N, shell := Sh} <- P, login_shell(Sh)],
    Priv = [{<<"group:", Gr/binary, ":", M/binary>>, <<"member">>} || Gr <- ?PRIV_GROUPS, M <- maps:get(Gr, G, [])],
    maps:from_list(Uid0 ++ Login ++ Priv).

%% [#{name, uid, shell}]
-spec passwd(binary()) -> [map()].
passwd(B) ->
    [#{name => N, uid => binary_to_integer(U), shell => Sh}
     || L <- lines(B), [N, _, U, _, _, _, Sh | _] <- [binary:split(L, <<":">>, [global])],
        N =/= <<>>, re:run(U, <<"^[0-9]+$">>) =/= nomatch].

login_shell(Sh) ->
    Sh =/= <<>> andalso binary:match(Sh, [<<"nologin">>, <<"/false">>, <<"/sync">>, <<"/shutdown">>, <<"/halt">>]) =:= nomatch.

%% #{Group => [Member]}
-spec groups(binary()) -> map().
groups(B) ->
    maps:from_list([{G, lists:usort([M || M <- binary:split(Ms, <<",">>, [global, trim_all])])}
                    || L <- lines(B), [G, _, _, Ms | _] <- [binary:split(L, <<":">>, [global])], G =/= <<>>]).

%% -- updates --------------------------------------------------------------------------------

updates(Apt) -> #{<<"updates:unattended">> => apt_periodic(Apt)}.

%% APT::Periodic::Unattended-Upgrade in the files (the last one read wins).
-spec apt_periodic([binary()]) -> binary().
apt_periodic(Contents) ->
    lists:foldl(fun(C, Acc) ->
                    case re:run(C, <<"APT::Periodic::Unattended-Upgrade\\s+\"([^\"]*)\"">>, [{capture, all_but_first, binary}]) of
                        {match, [V]} -> V;
                        _ -> Acc
                    end
                end, <<"unset">>, Contents).

%% -- the drift ----------------------------------------------------------------------------------

%% [#{key, change => added | removed | changed, from, to, severity, component, title, detail}]
-spec diff(map(), map()) -> [map()].
diff(Base, Now) ->
    Keys = lists:usort(maps:keys(Base) ++ maps:keys(Now)),
    [drift(K, maps:get(K, Base, undefined), maps:get(K, Now, undefined))
     || K <- Keys, maps:get(K, Base, undefined) =/= maps:get(K, Now, undefined)].

drift(K, From, To) ->
    Change = case {From, To} of {undefined, _} -> added; {_, undefined} -> removed; _ -> changed end,
    {Sev, Comp, What} = judge(K, From, To),
    #{key => K, change => Change, from => null(From), to => null(To), severity => Sev, component => Comp,
      title => What,
      detail => iolist_to_binary([What, <<" (">>, K, <<": ">>, show(From), <<" -> ">>, show(To),
                                  <<"). The host differs from its accepted configuration. If this was meant, accept it: "
                                    "sudo antodon posture accept ">>, K])}.

null(undefined) -> null;
null(V) -> V.

show(undefined) -> <<"none">>;
show(V) -> V.

judge(<<"port:", P/binary>>, _, <<"exposed">>) -> {4, <<"firewall">>, <<"A port is now open to the internet: ", P/binary>>};
judge(<<"port:", P/binary>>, <<"exposed">>, _) -> {1, <<"firewall">>, <<"A port is no longer open to the internet: ", P/binary>>};
judge(<<"port:", P/binary>>, _, _) -> {2, <<"firewall">>, <<"A listening port changed: ", P/binary>>};
judge(<<"container:", N/binary>>, undefined, To) ->
    {case binary:match(To, <<"privileged">>) of nomatch -> 3; _ -> 4 end, <<"firewall">>, <<"A new container: ", N/binary>>};
judge(<<"container:", N/binary>>, _, undefined) -> {1, <<"firewall">>, <<"A container is gone: ", N/binary>>};
judge(<<"container:", N/binary>>, From, To) ->
    Worse = binary:match(To, <<"privileged">>) =/= nomatch andalso binary:match(From, <<"privileged">>) =:= nomatch,
    {case Worse of true -> 4; false -> 2 end, <<"firewall">>, <<"A container changed: ", N/binary>>};
judge(<<"sysctl:", N/binary>>, _, _) -> {2, <<"network">>, <<"A kernel network setting changed: ", N/binary>>};
judge(<<"ssh:", O/binary>>, From, To) -> {ssh_severity(O, From, To), <<"ssh">>, <<"SSH setting changed: ", O/binary>>};
judge(<<"account:uid0:", N/binary>>, undefined, _) -> {5, <<"accounts">>, <<"A new account with root's uid 0: ", N/binary>>};
judge(<<"account:login:", N/binary>>, undefined, _) -> {3, <<"accounts">>, <<"A new account that can log in: ", N/binary>>};
judge(<<"account:", _/binary>> = K, _, undefined) -> {1, <<"accounts">>, <<"An account no longer has this: ", K/binary>>};
judge(<<"account:", _/binary>> = K, _, _) -> {2, <<"accounts">>, <<"An account changed: ", K/binary>>};
judge(<<"group:", GM/binary>>, undefined, _) -> {4, <<"accounts">>, <<"A new member of a privileged group: ", GM/binary>>};
judge(<<"group:", GM/binary>>, _, _) -> {1, <<"accounts">>, <<"No longer in a privileged group: ", GM/binary>>};
judge(<<"suid:", P/binary>>, undefined, To) ->
    {4, <<"os-linux">>, <<"A new ", (hd(binary:split(To, <<" ">>)))/binary, " program: ", P/binary>>};
judge(<<"suid:", P/binary>>, _, undefined) -> {1, <<"os-linux">>, <<"No longer setuid/setgid: ", P/binary>>};
judge(<<"suid:", P/binary>>, _, _) -> {3, <<"os-linux">>, <<"A setuid/setgid program changed: ", P/binary>>};
judge(<<"docker:socket">>, _, <<_, _, _, O, _/binary>> = To) when O =:= $2; O =:= $3; O =:= $6; O =:= $7 ->
    {5, <<"os-linux">>, <<"Anyone on this host can control Docker (its socket is world-writable: root for anyone): ", To/binary>>};
judge(<<"docker:socket">>, _, To) -> {2, <<"os-linux">>, <<"The Docker socket's permissions changed: ", To/binary>>};
judge(<<"updates:unattended">>, _, To) when To =/= <<"1">> -> {3, <<"packages">>, <<"Automatic security updates are off">>};
judge(<<"updates:unattended">>, _, _) -> {1, <<"packages">>, <<"Automatic security updates are on">>};
judge(K, _, _) -> {2, <<"os-linux">>, <<"A configuration fact changed: ", K/binary>>}.

ssh_severity(<<"permitrootlogin">>, _, <<"yes">>) -> 5;
ssh_severity(<<"permitemptypasswords">>, _, <<"yes">>) -> 5;
ssh_severity(O, _, <<"yes">>) when O =:= <<"passwordauthentication">>; O =:= <<"kbdinteractiveauthentication">>;
                                   O =:= <<"challengeresponseauthentication">>; O =:= <<"permittunnel">>;
                                   O =:= <<"gatewayports">> -> 4;
ssh_severity(_, _, <<"no">>) -> 1;
ssh_severity(_, _, _) -> 2.

b(V) when is_binary(V) -> V;
b(V) when is_integer(V) -> integer_to_binary(V);
b(V) when is_atom(V) -> atom_to_binary(V);
b(V) -> iolist_to_binary(io_lib:format("~0p", [V])).
