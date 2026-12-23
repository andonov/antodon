%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% psim_antodon.erl — a simulated component's logs through Antodon's real
%% detection: the lines its services would write (sshd, openvpn, nginx, the
%% firewall's drop log), parsed by Antodon's own parsers into OCSF events,
%% matched by the shipped rules and correlations (detect_engine), and the
%% attack attempts given to the coordinated-attack detector
%% (detect_campaign). What the simulation measures is what ships.
%%
%% What a component's kind logs, and so what Antodon can see:
%%   linux, db, firewall, dns, ws   failed logins: sshd ("Failed password")
%%   vpn                            failed logins: openvpn (a failed handshake)
%%   web                            exploits and requests: nginx's access log
%%   mail                           failed logins: dovecot (IMAP)
%%   web                            failed logins: a POST /login answered 401
%%   any                            probes of closed ports: the firewall's drop log
%%
%%   Eng = psim_antodon:engine()                   (loaded once, shared)
%%   {Proposals, State1} = psim_antodon:step(Events, From, To, Ctx, State)
-module(psim_antodon).

-export([engine/0, new/0, step/5, line_event/4]).

-define(S, 1_000_000_000).
-define(CAP, 60).                  %% events of one source and kind a step: 720 a minute, above every rule's count (the flood's 600 a minute)
-define(CAMPAIGN_EVERY_NS, 30 * ?S).
-define(MAX_REQUESTS, 20).
-define(FRESH_MS, 1_800_000).
-define(RANGE_MIN, 8).

-define(ACCOUNTS, [<<"admin">>, <<"test">>, <<"user">>, <<"oracle">>, <<"postgres">>, <<"ubuntu">>, <<"guest">>,
                   <<"info">>, <<"support">>, <<"sales">>, <<"backup">>, <<"git">>, <<"ftpuser">>, <<"deploy">>]).
-define(PATHS, [<<"/.env">>, <<"/.git/config">>, <<"/wp-login.php">>, <<"/vendor/phpunit/phpunit/src/Util/PHP/eval-stdin.php">>,
                <<"/cgi-bin/luci">>, <<"/phpmyadmin/index.php">>]).
-define(PORTS, [21, 23, 25, 110, 135, 139, 445, 1433, 1521, 3306, 3389, 5432, 5900, 6379, 8080, 9200, 11211, 27017]).

%% The shipped rules, compiled once for every component of the run.
-spec engine() -> map().
engine() ->
    case persistent_term:get({?MODULE, engine}, undefined) of
        undefined ->
            {Eng, []} = detect_engine:load([filename:join(code:priv_dir(detect), "rules")]),
            persistent_term:put({?MODULE, engine}, Eng),
            Eng;
        Eng -> Eng
    end.

new() -> #{corr => detect_engine:new_state(), camp => detect_campaign:new(), asked => #{}, attempts => #{}}.

%% One step of a component: Events [{Cid, Ev, Src, N}] in [From, To) (ns).
%% Ctx: #{kind, addr}. Proposals: [{block_ip, Src | Range, Hours, Finding}],
%% and the sources Antodon saw at all (suspects for the site's manager).
-spec step([tuple()], integer(), integer(), map(), map()) -> {[tuple()], [binary()], map()}.
step(Events, From, To, Ctx, S0) ->
    Eng = engine(),
    {Props, Seen, S1} = lists:foldl(fun(E, Acc) -> event(Eng, E, From, To, Ctx, Acc) end, {[], [], S0}, Events),
    {CampProps, S2} = case From div ?CAMPAIGN_EVERY_NS =/= To div ?CAMPAIGN_EVERY_NS of
        true -> campaigns(To div 1_000_000, S1);
        false -> {[], S1}
    end,
    {lists:reverse(Props) ++ CampProps, lists:usort(Seen), S2}.

event(Eng, {Cid, Ev, Src, N}, From, To, #{kind := Kind} = Ctx, {Props, Seen, #{corr := CS0, camp := Camp0, attempts := At0} = S}) ->
    Count = min(N, ?CAP),
    Key = {Cid, Src},
    K0 = maps:get(Key, At0, 0),
    Span = max(1, (To - From) div max(1, Count)),
    {Ps, Matched, CS, Camp} = lists:foldl(
        fun(I, {P, M, CS1, Cp}) ->
            T = (From + (I - 1) * Span) div 1_000_000,
            case line_event(Kind, Ev, Src, #{n => K0 + I, target => maps:get(addr, Ctx), t => T, legit => legit(Cid)}) of
                none -> {P, M, CS1, Cp};
                E ->
                    {_Matched, Hits, Attempts, CS2} = detect_engine:match(Eng, E, CS1),
                    Cp1 = lists:foldl(fun({AK, AE}, A) -> detect_campaign:add(A, AK, attempt(AK, AE), T) end, Cp, Attempts),
                    %% a suspect (for the site's manager): attack-grade evidence (a probe, a
                    %% web attack path, a keyless VPN packet) or a correlation that fired
                    Suspect = lists:any(fun({AK, _}) -> not lists:member(AK, [ssh, mail, weblogin]) end, Attempts) orelse
                              lists:any(fun({_, #{kind := Hk}}) -> Hk =:= correlation end, Hits),
                    {[P1 || {R, H} <- Hits, P1 <- proposal(R, H)] ++ P, M orelse Suspect, CS2, Cp1}
            end
        end, {[], false, CS0, Camp0}, lists:seq(1, Count)),
    Mt0 = Matched,
    {Ps ++ Props, case Mt0 of true -> [Src | Seen]; false -> Seen end,
     S#{corr := CS, camp := Camp, attempts := At0#{Key => K0 + Count}}}.

%% A correlation that proposes a block: on its group's address. A rule in
%% shadow ("x-antodon-stage") blocks nothing, as on the node.
proposal(#{stage := shadow}, _) -> [];
proposal(#{id := Id, response := #{action := <<"block_ip">>, hours := H}}, #{kind := correlation, group := G}) ->
    case maps:get(<<"src_endpoint.ip">>, G, undefined) of
        Ip when is_binary(Ip) -> [{block_ip, Ip, H, Id}];
        _ -> []
    end;
proposal(_, _) -> [].

attempt(Kind, E) ->
    F = case Kind of
        ssh -> get_in([<<"user">>, <<"name">>], E);
        mail -> get_in([<<"user">>, <<"name">>], E);
        web -> get_in([<<"url">>, <<"path">>], E);
        scan -> get_in([<<"dst_endpoint">>, <<"port">>], E);
        _ -> undefined
    end,
    #{ip => get_in([<<"src_endpoint">>, <<"ip">>], E), feature => case F of null -> undefined; _ -> F end}.

get_in([], V) -> V;
get_in([K | Ks], M) when is_map(M) -> get_in(Ks, maps:get(K, M, null));
get_in(_, _) -> null.

%% detect_campaign over this component's attempts, as the node runs it every
%% 30 s: members with enough recent attempts, each once, a range for a
%% network of 8 or more, at most 20 a time.
campaigns(NowMs, #{camp := Camp0, asked := Asked0} = S) ->
    {Cs, Camp} = detect_campaign:evaluate(Camp0, NowMs),
    Ips = maps:get(ips, Camp),
    {Props, Asked, _} = lists:foldl(fun(C, Acc) -> campaign(C, Ips, NowMs, Acc) end, {[], Asked0, ?MAX_REQUESTS}, Cs),
    {lists:reverse(Props), S#{camp := Camp, asked := Asked}}.

campaign(_C, _Ips, _Now, {_, _, 0} = Acc) -> Acc;
campaign(#{type := <<"network">>, key := <<"campaign:network:", Range/binary>>, members := Ms}, _Ips, Now, {P, A, Left})
  when length(Ms) >= ?RANGE_MIN ->
    case maps:is_key(Range, A) of
        true -> {P, A, Left};
        false -> {[{block_ip, Range, 24, <<"campaign:network">>} | P],
                  maps:merge(maps:from_list([{Ip, Now} || {Ip, _} <- Ms]), A#{Range => Now}), Left - 1}
    end;
campaign(#{type := Type, members := Ms, min_attempts := Min}, Ips, Now, {P, A, Left}) ->
    Want = [Ip || {Ip, N} <- Ms, N >= Min, not maps:is_key(Ip, A),
                  maps:get(last, maps:get(Ip, Ips, #{last => 0})) > Now - ?FRESH_MS],
    Take = lists:sublist(Want, Left),
    {[{block_ip, Ip, 24, <<"campaign:", Type/binary>>} || Ip <- Take] ++ P,
     maps:merge(A, maps:from_list([{Ip, Now} || Ip <- Take])), Left - length(Take)}.

%% -- the lines a component writes, through Antodon's parsers ------------------------------

%% One event as Antodon would see it (an OCSF map), or none (nothing Antodon
%% reads). The parse is cached per kind, event, source and variant; only the
%% time changes.
-spec line_event(atom(), atom(), binary(), map()) -> map() | none.
line_event(Kind, Ev, Src, #{n := N, target := Target, t := T} = Ctx) ->
    Legit = maps:get(legit, Ctx, false),
    case variant(Kind, Ev, Src, N, Target) of
        none -> none;
        V0 ->
            %% a legitimate user mistypes their own name, not root's
            V = case Legit andalso V0 =:= <<"root">> of
                true -> <<"user", (integer_to_binary(erlang:phash2(Src, 1000)))/binary>>;
                false -> V0
            end,
            Cache = {?MODULE, line, Kind, Ev, Src, V, Legit},
            E = case get(Cache) of
                undefined -> E0 = parse(Kind, Ev, Src, V, Legit), put(Cache, E0), E0;
                E0 -> E0
            end,
            case E of none -> none; _ -> E#{<<"time">> => T} end
    end.

%% what changes between two lines of one source: the account, the path, the port
variant(K, Ev, _Src, _N, _T) when (K =:= linux orelse K =:= db orelse K =:= firewall orelse K =:= dns orelse K =:= ws
                                   orelse K =:= vpn), Ev =:= auth_same -> <<"root">>;
variant(K, auth_distinct, _Src, N, _T) ->
    case K of
        web -> <<"/login">>;
        _ -> lists:nth(1 + (N - 1) rem length(?ACCOUNTS), ?ACCOUNTS)
    end;
variant(mail, auth_same, _Src, _N, _T) -> <<"root">>;
variant(web, auth_same, _Src, _N, _T) -> <<"/login">>;
variant(web, exploit, _Src, N, _T) -> lists:nth(1 + (N - 1) rem length(?PATHS), ?PATHS);
variant(web, request, _Src, _N, _T) -> <<"/">>;
variant(_K, probe, Src, _N, Target) -> lists:nth(1 + erlang:phash2({Src, Target}, length(?PORTS)), ?PORTS);
variant(_, _, _, _, _) -> none.

%% a VPN user has the server's key: a wrong password is an authentication
%% failure (Antodon does not count those as a scan); an attacker has no key: a
%% keyless packet
parse(vpn, Ev, Src, User, true) when Ev =:= auth_same; Ev =:= auth_distinct ->
    journal(<<"openvpn">>, <<Src/binary, ":40000 TLS Auth Error: Auth Username/Password verification failed for peer ", User/binary>>);
parse(vpn, Ev, Src, _User, false) when Ev =:= auth_same; Ev =:= auth_distinct ->
    journal(<<"openvpn">>, <<"TLS Error: cannot locate HMAC in incoming packet from [AF_INET]", Src/binary, ":40000">>);
parse(K, Ev, Src, V, _Legit) -> parse(K, Ev, Src, V).

parse(mail, Ev, Src, User) when Ev =:= auth_same; Ev =:= auth_distinct ->
    journal(<<"dovecot">>, <<"imap-login: Disconnected (auth failed, 1 attempts in 2 secs): user=<", User/binary,
                             ">, method=PLAIN, rip=", Src/binary, ", lip=192.0.2.1, TLS">>);
parse(web, Ev, Src, Path) when Ev =:= auth_same; Ev =:= auth_distinct ->
    web(<<Src/binary, " - - [22/Dec/2026:22:08:28 +0000] \"POST ", Path/binary, " HTTP/1.1\" 401 40 \"-\" \"Mozilla/5.0\"">>);
parse(_K, Ev, Src, User) when Ev =:= auth_same; Ev =:= auth_distinct ->
    journal(<<"sshd">>, <<"Failed password for ", User/binary, " from ", Src/binary, " port 40000 ssh2">>);
parse(_K, probe, Src, Port) ->
    journal(<<"kernel">>, <<"antodon-drop: IN=eth0 OUT= MAC=00 SRC=", Src/binary, " DST=192.0.2.1 LEN=44 PROTO=TCP SPT=40000 DPT=",
                            (integer_to_binary(Port))/binary>>);
parse(web, Ev, Src, Path) ->
    Status = case Ev of exploit -> <<"404">>; _ -> <<"200">> end,
    web(<<Src/binary, " - - [22/Dec/2026:22:08:28 +0000] \"GET ", Path/binary, " HTTP/1.1\" ", Status/binary,
          " 162 \"-\" \"Mozilla/5.0\"">>).

web(Line) ->
    case collect_nginx:line_record(Line, <<"sim">>) of
        {ok, R} -> {ok, E} = ocsf:from_record(R), E;
        error -> none
    end.

legit(Cid) ->
    case psim_scenario:campaign(Cid) of
        #{legit := true} -> true;
        _ -> false
    end.

journal(Ident, Msg) ->
    case ocsf:from_record(collect_journald:record(#{<<"SYSLOG_IDENTIFIER">> => Ident, <<"MESSAGE">> => Msg,
                                                    <<"_HOSTNAME">> => <<"sim">>, <<"__REALTIME_TIMESTAMP">> => <<"0">>,
                                                    <<"__CURSOR">> => <<"sim">>})) of
        {ok, E} -> E;
        _ -> none
    end.
