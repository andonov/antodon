%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_cli.erl — the antodon command (spec FR-UI-07; R0 W8.3, W9.4),
%% for headless servers. It talks to the node's local API with the
%% operator token: ANTODON_CLI_TOKEN, else /etc/antodon/cli.token (mode
%% 0640 root:_antodon, so: sudo antodon ...); the node at ANTODON_URL, else
%% http://127.0.0.1:9440.
%%
%%   antodon status
%%   antodon findings [--all]              antodon finding <id>
%%   antodon approve <id> | reject <id>    (approvals waiting: antodon status)
%%   antodon block <ip> [--hours N] [--reason TEXT]    antodon unblock <ip>
%%   antodon kill-switch on [--rollback] | off         antodon resume
%%   antodon events [--ip A] [--user U] [--text W] [--minutes N]
%%   antodon verify-audit
%%   antodon firewall-audit [--run] [--chains]   the last firewall and
%%                    routing audit (--run: audit now): the holes, the
%%                    listening ports against the input chain, Docker's
%%                    containers, the routes (--chains: every chain's rules)
%%   antodon knock [key]        port knocking: this host's key and its
%%                    line for a peer's file, the peers, recent knocks
%%   antodon knock <peer> [--ssh-port N]   knock on a peer, then check
%%                    its SSH answers
%%   antodon knock add <name> <key> [host[:port]] [from=CIDR,..] [ttl=S]
%%                    list a peer (/etc/antodon/knock-peers)
%%   antodon integrity [--run]   the last file integrity check (--run: now):
%%                    what changed in the watched files, system binaries
%%                    against their packages
%%   antodon setup    the first-run questions: the owner's sign-in
%%                    (password, authenticator app), automatic SSH
%%                    blocking, addresses never to block
%%
%% main/1 is the command (bin/antodon); run/2 takes the options and I/O,
%% so tests drive it, prompts and all.
-module(antodon_cli).

-export([main/1, run/2]).

%% the instance the owner's Messenger chat is with: the host
-define(MESSENGER_INSTANCE, "os-linux").

-define(TOKEN_FILE, "/etc/antodon/cli.token").
-define(NEVER_BLOCK, "/etc/antodon/never-block.list").

main(Args) ->
    {ok, _} = application:ensure_all_started(inets),
    Code = try run([unicode:characters_to_binary(A) || A <- Args], #{})
           catch throw:{exit, N} -> N
           end,
    halt(Code).

%% Opts: url, token, io => #{out, err, line(Prompt), secret(Prompt)},
%% never_block_file, restart_helper (fun), env (fun(Name) -> string | false).
-spec run([binary()], map()) -> 0 | 1 | 2.
run(Args, Opts0) ->
    Opts = defaults(Opts0),
    try command(Args, Opts)
    catch
        throw:{fail, Msg} -> err(Opts, Msg), 1;
        throw:{usage, Msg} -> err(Opts, Msg), err(Opts, usage()), 2
    end.

defaults(O) ->
    Env = maps:get(env, O, fun os:getenv/1),
    O1 = O#{env => Env,
            url => maps:get(url, O, case Env("ANTODON_URL") of V when is_list(V), V =/= "" -> V; _ -> "http://127.0.0.1:9440" end),
            never_block_file => maps:get(never_block_file, O, ?NEVER_BLOCK),
            restart_helper => maps:get(restart_helper, O, fun restart_helper/0),
            io => maps:merge(tty_io(), maps:get(io, O, #{}))},
    O1#{token => maps:get(token, O, fun() -> token(Env) end)}.

usage() ->
    <<"usage: antodon status | findings [--all] | finding <id> | approve <id> | reject <id>\n"
      "               | block <ip> [--hours N] [--reason TEXT] | unblock <ip>\n"
      "               | kill-switch on [--rollback] | kill-switch off | resume\n"
      "               | hold <component|all> [--reason TEXT] | release <component|all>\n"
      "               | events [--ip A] [--user U] [--text W] [--minutes N] | verify-audit | setup\n"
      "               | firewall-audit [--run] [--chains]\n"
      "               | knock [key] | knock <peer> [--ssh-port N] | knock add <name> <key> [host[:port]] [from=..] [ttl=..]\n"
      "               | actors | actor <id>\n"
      "               | integrity [--run] | posture [--run] | posture accept <fact>... | posture accept --all\n"
      "               | messenger | messenger pair <code> | messenger key <person> | messenger revoke <id> | messenger all <id>">>.

%% -- commands -----------------------------------------------------------------

command([<<"status">>], O) ->
    #{<<"findings">> := F, <<"approvals">> := A, <<"firewall">> := Fw, <<"guard">> := G, <<"sources">> := Src,
      <<"model">> := M} = Ov = get(O, "/api/v1/overview"),
    out(O, [<<"Antodon on ">>, maps:get(<<"host">>, Ov, <<"?">>)]),
    out(O, [<<"  open findings     ">>, int(maps:get(<<"open">>, F)), sev_line(maps:get(<<"by_severity">>, F))]),
    out(O, [<<"  approvals waiting ">>, int(maps:get(<<"pending">>, A))]),
    [out(O, [<<"    ">>, maps:get(<<"id">>, X), <<"  ">>, maps:get(<<"summary">>, X, <<>>)])
     || X <- maps:get(<<"latest">>, A, [])],
    out(O, [<<"  blocked addresses ">>, int(length(maps:get(<<"blocks">>, Fw, []))),
            case maps:get(<<"helper">>, Fw, <<"ok">>) of <<"ok">> -> <<>>; H -> [<<"  (helper: ">>, H, <<")">>] end]),
    holds_out(G, O),
    out(O, [<<"  automation        ">>, case G of
              #{<<"kill_switch">> := true} -> <<"KILL SWITCH ON: nothing runs automatically">>;
              #{<<"paused">> := true} -> [<<"paused: ">>, maps:get(<<"paused_reason">>, G, <<>>)];
              #{<<"automatic_last_hour">> := N} -> [int(N), <<" automatic actions this hour">>];
              _ -> <<"not running">>
          end]),
    out(O, [<<"  log sources       ">>, lists:join(<<", ">>, [[K, <<" ">>, maps:get(<<"state">>, V, <<"?">>)]
                                                              || {K, V} <- lists:sort(maps:to_list(Src))])]),
    out(O, [<<"  model             ">>, case M of #{<<"configured">> := true, <<"model">> := Mo} -> Mo;
                                               _ -> <<"none (prepared explanations)">> end]),
    0;
command([<<"findings">> | Rest], O) ->
    Q = case Rest of [<<"--all">>] -> "?status=all"; [] -> ""; _ -> throw({usage, <<"findings [--all]">>}) end,
    #{<<"findings">> := Fs} = get(O, "/api/v1/findings" ++ Q),
    case Fs of
        [] -> out(O, <<"No findings.">>);
        _ -> [out(O, [pad(sev(maps:get(<<"severity_id">>, F, 1)), 14), pad(maps:get(<<"id">>, F), 20),
                      pad(maps:get(<<"instance">>, F, <<>>), 10), maps:get(<<"title">>, F, <<>>),
                      case maps:get(<<"entity">>, F, null) of null -> <<>>; E -> [<<"  [">>, E, <<"]">>] end])
              || F <- Fs]
    end,
    0;
command([<<"finding">>, Id], O) ->
    #{<<"finding">> := F} = get(O, "/api/v1/findings/" ++ q(Id)),
    out(O, [sev(maps:get(<<"severity_id">>, F, 1)), <<"  ">>, maps:get(<<"title">>, F, <<>>)]),
    [out(O, [pad(K, 12), V]) || {K, V} <- [{<<"component">>, maps:get(<<"instance">>, F, <<>>)},
                                           {<<"about">>, maps:get(<<"entity">>, F, <<>>)},
                                           {<<"status">>, maps:get(<<"status">>, F, <<>>)},
                                           {<<"seen">>, [int(maps:get(<<"occurrences">>, F, 1)), <<" time(s)">>]}]],
    case maps:get(<<"description">>, F, <<>>) of <<>> -> ok; D -> out(O, [<<"\n">>, D]) end,
    out(O, <<"\nevidence:">>),
    [out(O, [<<"  ">>, maps:get(<<"message">>, E, <<>>)]) || E <- maps:get(<<"evidence">>, F, [])],
    0;
command([Decision, Id], O) when Decision =:= <<"approve">>; Decision =:= <<"reject">> ->
    #{<<"approval">> := A} = post(O, "/api/v1/approvals/" ++ q(Id) ++ "/" ++ binary_to_list(Decision), #{}),
    out(O, [maps:get(<<"id">>, A), <<": ">>, maps:get(<<"status">>, A),
            case maps:get(<<"result">>, A, null) of null -> <<>>; R when is_binary(R) -> [<<" (">>, R, <<")">>]; _ -> <<>> end]),
    0;
command([<<"block">>, Ip | Rest], O) ->
    Flags = flags(Rest, [<<"--hours">>, <<"--reason">>]),
    Body0 = #{ip => Ip},
    Body1 = case maps:find(<<"--hours">>, Flags) of
        {ok, H} -> Body0#{hours => try binary_to_integer(H) catch _:_ -> throw({usage, <<"--hours: a whole number">>}) end};
        error -> Body0
    end,
    Body = case maps:find(<<"--reason">>, Flags) of {ok, R} -> Body1#{reason => R}; error -> Body1 end,
    #{<<"result">> := Res} = post(O, "/api/v1/firewall/block", Body),
    out(O, [<<"blocked ">>, Ip, <<" until ">>, time(maps:get(<<"expires_at">>, Res, 0) * 1000)]),
    0;
command([<<"unblock">>, Ip], O) ->
    _ = post(O, "/api/v1/firewall/unblock", #{ip => Ip}),
    out(O, [<<"unblocked ">>, Ip]),
    0;
command([<<"kill-switch">>, <<"on">> | Rest], O) ->
    Rollback = case Rest of [] -> false; [<<"--rollback">>] -> true; _ -> throw({usage, <<"kill-switch on [--rollback]">>}) end,
    R = post(O, "/api/v1/guard/kill_switch_on", #{rollback => Rollback}),
    out(O, <<"Kill switch on: nothing runs automatically; actions wait for approval.">>),
    case maps:get(<<"rolled_back">>, R, []) of
        [] -> ok;
        Ips -> out(O, [<<"Removed ">>, int(length(Ips)), <<" block(s): ">>, lists:join(<<", ">>, Ips)])
    end,
    0;
command([<<"kill-switch">>, <<"off">>], O) ->
    _ = post(O, "/api/v1/guard/kill_switch_off", #{}),
    out(O, <<"Kill switch off: automatic actions run where a component's policy allows them.">>),
    0;
command([<<"hold">>, Target | Rest], O) ->
    Flags = flags(Rest, [<<"--reason">>]),
    R = post(O, "/api/v1/guard/hold", maps:merge(#{instance => target(Target)},
                                                 case maps:find(<<"--reason">>, Flags) of {ok, W} -> #{reason => W}; error -> #{} end)),
    out(O, [<<"Held: ">>, Target, <<". Its automatic actions wait for your approval; yours run.">>]),
    holds_out(R, O),
    0;
command([<<"release">>, Target], O) ->
    R = post(O, "/api/v1/guard/release", #{instance => target(Target)}),
    out(O, [<<"Released: ">>, Target]),
    holds_out(R, O),
    0;
command([<<"resume">>], O) ->
    _ = post(O, "/api/v1/guard/resume", #{}),
    out(O, <<"Automation resumed.">>),
    0;
command([<<"events">> | Rest], O) ->
    Flags = flags(Rest, [<<"--ip">>, <<"--user">>, <<"--text">>, <<"--minutes">>]),
    Qs = uri_string:compose_query([{binary_to_list(binary:part(K, 2, byte_size(K) - 2)), binary_to_list(V)}
                                   || {K, V} <- lists:sort(maps:to_list(Flags))] ++ [{"limit", "100"}]),
    #{<<"events">> := Es} = get(O, "/api/v1/events?" ++ Qs),
    [out(O, [time(maps:get(<<"time">>, E, 0)), <<"  ">>, maps:get(<<"message">>, E, <<>>)]) || E <- lists:reverse(Es)],
    out(O, [int(length(Es)), <<" event(s)">>]),
    0;
command([<<"verify-audit">>], O) ->
    case post(O, "/api/v1/audit/verify", #{}) of
        #{<<"ok">> := true, <<"records">> := N, <<"head">> := #{<<"hash">> := H}} ->
            out(O, [<<"Audit log intact: ">>, int(N), <<" records, head ">>, H]), 0;
        #{<<"ok">> := false, <<"problem">> := #{<<"seq">> := S, <<"reason">> := Why}} ->
            err(O, [<<"AUDIT LOG BROKEN at record ">>, int(S), <<": ">>, Why]), 1
    end;
command([<<"firewall-audit">> | Rest], O) ->
    lists:all(fun(A) -> lists:member(A, [<<"--run">>, <<"--chains">>]) end, Rest)
        orelse throw({usage, <<"firewall-audit [--run] [--chains]">>}),
    R0 = case lists:member(<<"--run">>, Rest) of
        true -> post(O#{http_timeout => 200_000}, "/api/v1/netaudit/run", #{});
        false -> get(O, "/api/v1/netaudit")
    end,
    R = case R0 of
        #{<<"at">> := null} -> post(O#{http_timeout => 200_000}, "/api/v1/netaudit/run", #{});
        _ -> R0
    end,
    case R of
        #{<<"error">> := E} -> err(O, [<<"The last audit could not read the network: ">>, E]), 1;
        _ -> netaudit_out(R, lists:member(<<"--chains">>, Rest), O), 0
    end;
%% The Averato Messenger: one chat with the host (os-linux) that gets every
%% component's notifications (notify_for); /notify in that chat picks groups.
command([<<"messenger">>], O) ->
    #{<<"keys">> := Ks} = get(O, "/api/profiles/" ++ ?MESSENGER_INSTANCE ++ "/averato-keys"),
    case Ks of
        [] -> out(O, <<"No phone yet. In the Averato Messenger: Chats, AI agent, pair: it shows a code; then\n"
                       "  sudo antodon messenger pair <code>">>);
        _ -> [out(O, [pad(maps:get(<<"id">>, K), 18), pad(maps:get(<<"person">>, K, <<>>), 14),
                      case maps:get(<<"kind">>, K, null) of <<"peer">> -> <<"paired  ">>; _ -> <<"key     ">> end,
                      case maps:get(<<"notify">>, K, true) of true -> <<"notifications on">>; _ -> <<"quiet">> end,
                      case maps:get(<<"notify_for">>, K, []) of
                          [] -> <<>>;
                          [<<"*">>] -> <<" (every component's)">>;
                          F -> [<<" (also ">>, lists:join(<<", ">>, F), <<")">>]
                      end])
              || K <- Ks],
             out(O, <<"\nIn the chat: /notify shows where notifications go; /notify group <n> on sends them to a group\n"
                      "you invited the agent into (everyone there sees them).">>)
    end,
    0;
command([<<"messenger">>, <<"pair">>, Code], O) ->
    R = post(O, "/api/profiles/" ++ ?MESSENGER_INSTANCE ++ "/averato-keys",
             #{pairing_code => Code, person => <<"owner">>, notify_for => [<<"*">>]}),
    #{<<"paired">> := #{<<"id">> := Id}} = R,
    out(O, [<<"Paired (">>, Id, <<"). The companion (eagent-peer) connects it to your phone; this host's alerts and\n"
            "what waits for you come into that chat.">>]),
    %% the companion connects out to Averato only once a phone is paired
    case (maps:get(run, O, fun run_cmd/1))("systemctl enable --now antodon-peer.service") of
        ok -> out(O, <<"The companion is started (antodon-peer.service).">>);
        {error, _} -> out(O, <<"Start the companion: sudo systemctl enable --now antodon-peer.service">>)
    end,
    0;
command([<<"messenger">>, <<"key">>, Person], O) ->
    #{<<"key">> := K} = R = post(O, "/api/profiles/" ++ ?MESSENGER_INSTANCE ++ "/averato-keys",
                                 #{person => Person, notify_for => [<<"*">>]}),
    out(O, [<<"Key for ">>, Person, <<" (shown only now): ">>, K, <<"\nService address: ">>,
            case maps:get(<<"service_address">>, R, null) of null -> <<"(set EAGENT_AVERATO_URL: the https address the phone reaches)">>; A -> A end,
            <<"\nAgent: ">>, list_to_binary(?MESSENGER_INSTANCE)]),
    0;
%% an existing pairing (or key): every component's notifications, those made later too
command([<<"messenger">>, <<"all">>, Id], O) ->
    _ = ok_body(req(O, patch, "/api/profiles/" ++ ?MESSENGER_INSTANCE ++ "/averato-keys/" ++ to_list(Id),
                    #{notify_for => [<<"*">>]})),
    out(O, [Id, <<": every component's notifications, those added later too (critical assets' owners).">>]),
    0;
command([<<"messenger">>, <<"revoke">>, Id], O) ->
    _ = ok_body(req(O, delete, "/api/profiles/" ++ ?MESSENGER_INSTANCE ++ "/averato-keys/" ++ to_list(Id), none)),
    out(O, [<<"Revoked ">>, Id]),
    0;
command([<<"knock">>], O) ->
    St = get(O, "/api/v1/knock"),
    G = fun(K) -> maps:get(K, St, null) end,
    out(O, [<<"This host's line for a peer's knock-peers file (add its host[:port]):\n  ">>, G(<<"line">>)]),
    out(O, [<<"Receiving knocks: ">>, case G(<<"listening">>) of
                                           true -> <<"yes">>;
                                           false -> <<"no (knock_port is not set in /etc/antodon/helper.toml)">>;
                                           _ -> <<"unknown (the helper does not answer)">>
                                       end]),
    Peers = maps:get(<<"peers">>, St, []),
    out(O, [<<"\nPeers (">>, G(<<"peers_file">>), <<"): ">>, int(length(Peers))]),
    [out(O, [<<"  ">>, pad(maps:get(<<"name">>, P), 16),
             case maps:get(<<"host">>, P, null) of
                 null -> <<"(knocks here only)">>;
                 H -> [H, <<":">>, case maps:get(<<"port">>, P, null) of null -> <<"62201">>; Pt -> int(Pt) end]
             end,
             case maps:get(<<"from">>, P, []) of [] -> <<>>; F -> [<<"  from ">>, lists:join(<<",">>, F)] end])
     || P <- Peers],
    [out(O, [<<"  REFUSED line ">>, int(maps:get(<<"line">>, B)), <<": ">>, maps:get(<<"why">>, B)])
     || B <- maps:get(<<"peers_refused">>, St, [])],
    case maps:get(<<"recent">>, St, []) of
        [] -> ok;
        Rs ->
            out(O, <<"\nRecent knocks">>),
            [out(O, [<<"  ">>, time(maps:get(<<"at">>, R, 0)), <<"  ">>, pad(maps:get(<<"src">>, R, <<>>), 18),
                     maps:get(<<"result">>, R, <<>>), <<"  ">>, to_bin(maps:get(<<"peer">>, R, null)),
                     case maps:get(<<"why">>, R, null) of null -> <<>>; W -> [<<" (">>, W, <<")">>] end]) || R <- Rs]
    end,
    0;
command([<<"knock">>, <<"key">>], O) ->
    out(O, maps:get(<<"line">>, get(O, "/api/v1/knock"))),
    0;
command([<<"knock">>, <<"add">>, Name, Key | Rest], O) ->
    File = maps:get(knock_peers_file, O, "/etc/antodon/knock-peers"),
    Line = iolist_to_binary(lists:join(<<" ">>, [Name, Key | Rest])),
    case knock_wire:parse_peers(Line) of
        {[_], []} -> ok;
        {_, [{_, Why} | _]} -> throw({fail, Why})
    end,
    Old = case file:read_file(File) of {ok, B} -> B; {error, enoent} -> <<>>;
                                       {error, E} -> throw({fail, [<<"cannot read ">>, File, <<": ">>, to_bin(E)]}) end,
    {Existing, _} = knock_wire:parse_peers(Old),
    lists:any(fun(#{name := N}) -> N =:= Name end, Existing)
        andalso throw({fail, [<<"a peer named ">>, Name, <<" is listed already: edit ">>, File]}),
    Sep = case Old of <<>> -> <<"# Antodon hosts that may knock here, and that this host may knock on\n">>;
                      _ -> case binary:last(Old) of $\n -> <<>>; _ -> <<"\n">> end end,
    case file:write_file(File, [Sep, Line, $\n], [append]) of
        ok -> out(O, [<<"Listed ">>, Name, <<" in ">>, File, <<" (it takes effect at the next knock).">>]), 0;
        {error, eacces} -> throw({fail, [<<"cannot write ">>, File, <<": run as root (sudo antodon knock add ...)">>]});
        {error, E2} -> throw({fail, [<<"cannot write ">>, File, <<": ">>, to_bin(E2)]})
    end;
command([<<"knock">>, Peer | Rest], O) ->
    Flags = flags(Rest, [<<"--ssh-port">>]),
    SshPort = case maps:find(<<"--ssh-port">>, Flags) of
        {ok, P} -> try binary_to_integer(P) catch _:_ -> throw({usage, <<"--ssh-port: a port number">>}) end;
        error -> 22
    end,
    #{<<"address">> := Addr, <<"port">> := KPort, <<"ttl_s">> := Ttl} = post(O, "/api/v1/knock/" ++ q(Peer), #{}),
    out(O, [<<"Knocked on ">>, Peer, <<" (">>, Addr, <<":">>, int(KPort), <<"/udp); SSH should be open to this host for ">>,
            int(Ttl), <<" s.">>]),
    Probe = maps:get(ssh_probe, O, fun ssh_probe/2),
    case Probe(Addr, SshPort) of
        ok -> out(O, [<<"SSH answers on ">>, Addr, <<":">>, int(SshPort), <<".">>]), 0;
        {error, Why} ->
            err(O, [<<"SSH does not answer on ">>, Addr, <<":">>, int(SshPort), <<" (">>, to_bin(Why), <<"): is this host in ">>,
                    Peer, <<"'s knock-peers, its knock_port set, the clocks within 30 s?">>]),
            1
    end;
%% attackers recognised by what they do, across addresses
command([<<"actors">>], O) ->
    case maps:get(<<"actors">>, get(O, "/api/v1/actors"), []) of
        [] -> out(O, <<"No attacker recognised yet across addresses.">>);
        As ->
            out(O, <<"actor   waves  addresses  last seen             what it does">>),
            [out(O, [pad(maps:get(<<"id">>, A), 8), pad(int(maps:get(<<"waves">>, A)), 7), pad(int(maps:get(<<"addresses">>, A)), 11),
                     pad(time(maps:get(<<"last">>, A)), 22), actor_line(maps:get(<<"summary">>, A, #{}))]) || A <- As]
    end,
    0;
command([<<"actor">>, Id], O) ->
    A = get(O, "/api/v1/actors/" ++ to_list(Id)),
    S = maps:get(<<"summary">>, A, #{}),
    out(O, [<<"Attacker ">>, Id, <<": ">>, int(maps:get(<<"waves">>, A)), <<" wave(s), ">>, int(maps:get(<<"addresses">>, A)),
            <<" addresses, first seen ">>, time(maps:get(<<"first">>, A)), <<", last ">>, time(maps:get(<<"last">>, A))]),
    out(O, [<<"  does: ">>, actor_line(S)]),
    [out(O, [<<"  wave ">>, int(N), <<": ">>, time(maps:get(<<"start">>, W)), <<" to ">>, time(maps:get(<<"last">>, W)), <<", ">>,
             int(maps:get(<<"addresses">>, W)), <<" new address(es)">>])
     || {N, W} <- lists:enumerate(maps:get(<<"wave_list">>, A, []))],
    out(O, <<"\nWhere it points to (one server cannot see past the address that reaches it: indicators, not an origin):">>),
    case maps:get(<<"sources">>, A, []) of
        [] -> out(O, <<"  nothing yet">>);
        Srcs -> [out(O, [<<"  ">>, pad(maps:get(<<"confidence">>, X), 8), pad(maps:get(<<"kind">>, X), 17), to_bin(maps:get(<<"value">>, X)),
                         <<"  (">>, maps:get(<<"why">>, X), <<")">>]) || X <- Srcs]
    end,
    0;
%% the configuration against its accepted baseline
command([<<"posture">>, <<"accept">> | Facts], O) ->
    Body = case Facts of
        [<<"--all">>] -> #{facts => <<"all">>};
        [_ | _] -> #{facts => Facts};
        [] -> throw({usage, <<"posture accept <fact>... | posture accept --all">>})
    end,
    R = post(O#{http_timeout => 200_000}, "/api/v1/posture/accept", Body),
    out(O, [<<"Accepted: ">>, case maps:get(<<"accepted">>, R, []) of [] -> <<"nothing differed">>; A -> lists:join(<<", ">>, A) end]),
    posture_out(R, O),
    0;
command([<<"posture">> | Rest], O) ->
    R = case Rest of
        [] -> get(O, "/api/v1/posture");
        [<<"--run">>] -> post(O#{http_timeout => 200_000}, "/api/v1/posture/run", #{});
        _ -> throw({usage, <<"posture [--run]">>})
    end,
    posture_out(R, O),
    0;
command([<<"integrity">> | Rest], O) ->
    Run = case Rest of [] -> false; [<<"--run">>] -> true; _ -> throw({usage, <<"integrity [--run]">>}) end,
    R0 = case Run of
        true -> post(O#{http_timeout => 200_000}, "/api/v1/integrity/run", #{});
        false -> get(O, "/api/v1/integrity")
    end,
    R = case R0 of #{<<"at">> := null} -> post(O#{http_timeout => 200_000}, "/api/v1/integrity/run", #{}); _ -> R0 end,
    case R of
        #{<<"error">> := E} -> err(O, [<<"The last check could not read the files: ">>, E]), 1;
        _ ->
            G = fun(K, M) -> maps:get(K, M, null) end,
            out(O, [<<"File integrity, ">>, time(G(<<"at">>, R)), <<": ">>, int(G(<<"files">>, R)), <<" files watched">>,
                    case G(<<"baseline_made">>, R) of true -> <<" (the baseline made now)">>; _ -> <<>> end]),
            case maps:get(<<"changes">>, R, []) of
                [] -> out(O, <<"  no change since the check before">>);
                Cs -> [out(O, [<<"  ">>, pad(sev(G(<<"severity">>, C)), 14), G(<<"title">>, C)]) || C <- Cs]
            end,
            case maps:get(<<"package_activity">>, R, []) of
                [] -> ok;
                Ps -> out(O, [<<"  dpkg meanwhile: ">>, lists:join(<<", ">>, [[G(<<"action">>, P), <<" ">>, G(<<"package">>, P)] || P <- lists:sublist(Ps, 8)])])
            end,
            case G(<<"binaries">>, R) of
                #{<<"checked">> := N} = B ->
                    Mis = maps:get(<<"mismatched">>, B, []),
                    out(O, [<<"  system binaries: ">>, int(N), <<" checked against their packages, ">>,
                            case Mis of [] -> <<"all match">>; _ -> [int(length(Mis)), <<" DIFFER">>] end,
                            <<" (">>, time(G(<<"at">>, B)), <<")">>]),
                    [out(O, [<<"    DIFFERS  ">>, G(<<"path">>, M), <<"  (package ">>, G(<<"package">>, M), <<")">>]) || M <- Mis];
                _ -> ok
            end,
            0
    end;
command([<<"setup">>], O) -> setup(O);
command([], _O) -> throw({usage, <<"a command is needed">>});
command([C | _], _O) -> throw({usage, <<"unknown command or arguments: ", C/binary>>}).

%% -- setup: the first-run questions ---------------------------------------------

setup(O) ->
    #{<<"configured">> := Has} = Owner = get(O, "/api/v1/owner"),
    out(O, <<"Antodon setup\n">>),
    Go = case Has of
        true -> yes(O, [<<"An owner is set up (">>, maps:get(<<"name">>, Owner), <<"). Replace the sign-in?">>], false);
        false -> true
    end,
    Go andalso owner(O),
    ssh_blocking(O),
    never_block(O),
    out(O, <<"\nDone. Open the console from your computer through an SSH tunnel:\n"
             "  ssh -L 9440:127.0.0.1:9440 <this server>   then   http://127.0.0.1:9440/">>),
    0.

owner(O) ->
    Env = maps:get(env, O),
    Default = case Env("SUDO_USER") of U when is_list(U), U =/= "", U =/= "root" -> list_to_binary(U); _ -> <<"owner">> end,
    Name = ask(O, [<<"Owner's name [">>, Default, <<"]: ">>], Default),
    Pw = password(O, 3),
    #{<<"secret">> := Secret, <<"uri">> := Uri} = post(O, "/api/v1/owner/begin", #{name => Name, password => Pw}),
    out(O, [<<"\nAdd Antodon to your authenticator app (Aegis, Google Authenticator, 1Password...):\n"
              "  key:  ">>, group(Secret), <<"\n  type: time-based, 6 digits, every 30 s\n  or the link: ">>, Uri, <<"\n">>]),
    confirm(O, 3).

password(_O, 0) -> throw({fail, <<"no password set">>});
password(O, N) ->
    P1 = (maps:get(secret, maps:get(io, O)))(<<"Password (at least 12 characters): ">>),
    P2 = (maps:get(secret, maps:get(io, O)))(<<"Again: ">>),
    if
        P1 =/= P2 -> err(O, <<"The two differ.">>), password(O, N - 1);
        byte_size(P1) < 12 -> err(O, <<"Too short.">>), password(O, N - 1);
        true -> P1
    end.

confirm(_O, 0) -> throw({fail, <<"the codes did not fit: run antodon setup again">>});
confirm(O, N) ->
    Code = ask(O, <<"The 6-digit code the app shows now: ">>, <<>>),
    case req(O, post, "/api/v1/owner/confirm", #{code => Code}) of
        {200, _} -> out(O, <<"Sign-in set up.\n">>);
        {400, #{<<"error">> := Why}} -> err(O, Why), confirm(O, N - 1);
        {S, B} -> throw({fail, http_error(S, B)})
    end.

ssh_blocking(O) ->
    P = case req(O, get, "/api/v1/instances/ssh", none) of
        {200, #{<<"profile">> := Pr}} -> Pr;
        _ -> throw({fail, <<"the ssh component is missing: is the node fully started?">>})
    end,
    Now = lists:member(<<"block_ip">>, maps:get(<<"automatic">>, maps:get(<<"response_policy">>, P, #{}), [])),
    Want = yes(O, <<"Block addresses that attack SSH automatically, without asking you first?\n"
                    "(Blocks last 24 hours; your own sessions are never blocked.)">>, Now),
    case Want =:= Now of
        true -> ok;
        false ->
            Policy = #{<<"automatic">> => case Want of true -> [<<"block_ip">>]; false -> [] end},
            {200, _} = req(O, put, "/api/v1/instances/ssh", P#{<<"response_policy">> => Policy}),
            out(O, case Want of true -> <<"SSH attackers are blocked automatically.">>;
                                false -> <<"SSH blocks wait for your approval.">> end)
    end.

never_block(O) ->
    File = maps:get(never_block_file, O),
    Old = read_list(File),
    Here = connected_from(maps:get(env, O)),
    Suggest = lists:usort(Old ++ [H || H <- [Here], H =/= undefined]),
    out(O, <<"\nAddresses or ranges never to block (your office, your VPN), comma separated.">>),
    case Here of undefined -> ok; _ -> out(O, [<<"You are connected from ">>, Here, <<".">>]) end,
    Default = iolist_to_binary(lists:join(<<", ">>, Suggest)),
    Answer = ask(O, [<<"Never block [">>, Default, <<"]: ">>], Default),
    List = [string:trim(X) || X <- binary:split(Answer, [<<",">>, <<" ">>], [global, trim_all]), string:trim(X) =/= <<>>],
    case [X || X <- List, not cidr(X)] of
        [] -> ok;
        Bad -> throw({fail, [<<"not an address or range: ">>, lists:join(<<", ">>, Bad)]})
    end,
    case lists:sort(List) =:= lists:sort(Old) of
        true -> ok;
        false ->
            Text = [<<"# Addresses and ranges Antodon never blocks (antodon setup).\n">>, [[X, <<"\n">>] || X <- List]],
            case file:write_file(File, Text) of
                ok ->
                    _ = file:change_mode(File, 8#644),
                    (maps:get(restart_helper, O))(),
                    out(O, [<<"Saved to ">>, File, <<"; the helper was restarted.">>]);
                {error, eacces} -> throw({fail, [<<"cannot write ">>, File, <<": run sudo antodon setup">>]});
                {error, Why} -> throw({fail, io_lib:format("cannot write ~s: ~p", [File, Why])})
            end
    end.

%% Where the person running setup came from: SSH_CONNECTION (kept by sudo
%% only with -E) or SSH_CLIENT, else `who -m` (the terminal's login).
connected_from(Env) ->
    case [hd(string:lexemes(V, " ")) || K <- ["SSH_CONNECTION", "SSH_CLIENT"], V <- [Env(K)], is_list(V), V =/= ""] of
        [Ip | _] -> list_to_binary(Ip);
        [] ->
            case re:run(os:cmd("who -m 2>/dev/null"), "\\(([0-9a-fA-F:.]+)\\)", [{capture, all_but_first, binary}]) of
                {match, [Ip]} -> case cidr(Ip) of true -> Ip; false -> undefined end;
                _ -> undefined
            end
    end.

read_list(File) ->
    case file:read_file(File) of
        {ok, B} -> [L || Line <- binary:split(B, <<"\n">>, [global]),
                         L <- [string:trim(hd(binary:split(Line, <<"#">>)))], L =/= <<>>];
        _ -> []
    end.

cidr(X) ->
    {A, P} = case binary:split(X, <<"/">>) of [Ad, Pr] -> {Ad, Pr}; [Ad] -> {Ad, none} end,
    case inet:parse_strict_address(binary_to_list(A)) of
        {ok, T} ->
            Max = case tuple_size(T) of 4 -> 32; 8 -> 128 end,
            P =:= none orelse (catch binary_to_integer(P)) =< Max andalso (catch binary_to_integer(P)) >= 0;
        _ -> false
    end.

restart_helper() ->
    _ = os:cmd("systemctl restart antodon-helper 2>&1"),
    ok.

%% -- HTTP -----------------------------------------------------------------------

get(O, Path) -> ok_body(req(O, get, Path, none)).
post(O, Path, Body) -> ok_body(req(O, post, Path, Body)).

ok_body({S, B}) when S >= 200, S < 300 -> B;
ok_body({S, B}) -> throw({fail, http_error(S, B)}).

http_error(401, _) -> <<"the node refused the token: run as root (sudo antodon ...) or set ANTODON_CLI_TOKEN">>;
http_error(S, #{<<"error">> := E}) when is_binary(E) -> [E, <<" (">>, int(S), <<")">>];
http_error(S, _) -> [<<"HTTP ">>, int(S)].

req(O, Method, Path, Body) ->
    Token = case maps:get(token, O) of F when is_function(F) -> F(); T -> T end,
    Url = maps:get(url, O) ++ Path,
    H = [{"authorization", "Bearer " ++ to_list(Token)}, {"accept", "application/json"}],
    R = case Body of
        none -> {Url, H};
        _ -> {Url, H, "application/json", json:encode(Body)}
    end,
    case httpc:request(Method, R, [{timeout, maps:get(http_timeout, O, 30_000)}], [{body_format, binary}]) of
        {ok, {{_, S, _}, _, RB}} -> {S, case catch json:decode(RB) of M when is_map(M) -> M; _ -> #{} end};
        {error, _} -> throw({fail, [<<"cannot reach the node at ">>, maps:get(url, O), <<": is antodon running? (systemctl status antodon)">>]})
    end.

token(Env) ->
    case Env("ANTODON_CLI_TOKEN") of
        T when is_list(T), T =/= "" -> T;
        _ ->
            case file:read_file(?TOKEN_FILE) of
                {ok, B} -> binary_to_list(string:trim(B));
                {error, eacces} -> throw({fail, <<"cannot read " ?TOKEN_FILE ": run as root (sudo antodon ...)">>});
                {error, _} -> throw({fail, <<"no token: " ?TOKEN_FILE " is missing (is Antodon installed?)">>})
            end
    end.

%% -- terminal -------------------------------------------------------------------

tty_io() ->
    #{out => fun(L) -> io:put_chars([L, $\n]) end,
      err => fun(L) -> io:put_chars(standard_error, [L, $\n]) end,
      line => fun(P) -> case io:get_line(P) of eof -> <<>>; L -> string:trim(unicode:characters_to_binary(L)) end end,
      secret => fun(P) ->
                    io:put_chars(P),
                    _ = os:cmd("stty -F /dev/tty -echo 2>/dev/null"),
                    L = io:get_line(<<>>),
                    _ = os:cmd("stty -F /dev/tty echo 2>/dev/null"),
                    io:put_chars("\n"),
                    case L of eof -> <<>>; _ -> string:trim(unicode:characters_to_binary(L), trailing, "\r\n") end
                end}.

%% SSH answering, a few tries over 5 s (the opening takes a moment to arrive).
ssh_probe(Addr, Port) ->
    {ok, A} = inet:parse_address(binary_to_list(Addr)),
    ssh_probe(A, Port, 5).
ssh_probe(_, _, 0) -> {error, timeout};
ssh_probe(A, Port, N) ->
    Fam = case tuple_size(A) of 4 -> inet; 8 -> inet6 end,
    case gen_tcp:connect(A, Port, [binary, {active, false}, Fam], 1000) of
        {ok, S} -> gen_tcp:close(S), ok;
        {error, econnrefused} = E -> E;
        {error, _} -> timer:sleep(200), ssh_probe(A, Port, N - 1)
    end.

%% -- firewall-audit's report ------------------------------------------------------

netaudit_out(R, Chains, O) ->
    G = fun(K, M) -> maps:get(K, M, null) end,
    Pub = G(<<"public">>, R),
    out(O, [<<"Firewall and routing audit, ">>, time(G(<<"at">>, R)), <<" (">>, int(G(<<"took_ms">>, R)), <<" ms)">>]),
    out(O, [<<"  public side  ">>, lists:join(<<", ">>, maps:get(<<"interfaces">>, Pub, [])), <<"  ">>,
            lists:join(<<" ">>, maps:get(<<"v4">>, Pub, []) ++ maps:get(<<"v6">>, Pub, []))]),
    [out(O, [<<"  NOT READ     ">>, K, <<": ">>, V]) || {K, V} <- lists:sort(maps:to_list(maps:get(<<"errors">>, R, #{})))],
    Fs = maps:get(<<"findings">>, R, []),
    out(O, [<<"\nHoles and risks (">>, int(length(Fs)), <<")">>]),
    case Fs of [] -> out(O, <<"  none found">>); _ -> ok end,
    [begin
         out(O, [<<"  ">>, pad(sev(G(<<"severity">>, F)), 14), G(<<"title">>, F)]),
         out(O, [<<"                ">>, G(<<"recommendation">>, F)])
     end || F <- Fs],
    out(O, <<"\nListening on public addresses (a new connection from the internet)">>),
    case maps:get(<<"exposures">>, R, []) of
        [] -> out(O, <<"  none">>);
        Es -> [out(O, [<<"  ">>, pad([G(<<"proto">>, E), <<"/">>, int(G(<<"port">>, E))], 10),
                       pad(G(<<"address">>, E), 26), pad(G(<<"status">>, E), 10), pad(G(<<"class">>, E), 16),
                       step(G(<<"decided_by">>, E))]) || E <- Es]
    end,
    Dk = maps:get(<<"docker">>, R, #{}),
    out(O, [<<"\nDocker">>, case G(<<"available">>, Dk) of true -> <<>>; _ -> [<<": not read (">>, to_bin(G(<<"reason">>, Dk)), <<")">>] end]),
    [begin
         out(O, [<<"  ">>, G(<<"name">>, C), <<"  ">>, to_bin(G(<<"image">>, C)), <<"  ">>, to_bin(G(<<"state">>, C)),
                 <<"  network ">>, G(<<"network_mode">>, C), case G(<<"privileged">>, C) of true -> <<"  PRIVILEGED">>; _ -> <<>> end]),
         [out(O, [<<"    ">>, pad(G(<<"name">>, N), 16), pad(G(<<"address">>, N), 16),
                  case G(<<"route">>, N) of
                      null -> <<"no route from the host">>;
                      Rt -> [<<"route ">>, G(<<"dst">>, Rt), <<" dev ">>, to_bin(G(<<"dev">>, Rt))]
                  end]) || N <- maps:get(<<"networks">>, C, []), G(<<"address">>, N) =/= <<>>],
         [out(O, [<<"    publishes ">>, to_bin(G(<<"host_ip">>, P)), <<":">>, int(G(<<"host_port">>, P)), <<" -> ">>,
                  int(G(<<"container_port">>, P)), <<"/">>, G(<<"proto">>, P), <<"  ">>, reach(G(<<"reach">>, P)),
                  case G(<<"host_input_would">>, P) of
                      null -> <<>>; <<"accept">> -> <<>>;
                      _ -> <<" (the host's input chain would have dropped it)">>
                  end]) || P <- maps:get(<<"ports">>, C, [])],
         [out(O, [<<"    rule      ">>, G(<<"table">>, Ru), <<"/">>, G(<<"chain">>, Ru), <<" #">>, int(G(<<"rule">>, Ru)), <<"  ">>,
                  G(<<"raw">>, Ru)]) || Ru <- maps:get(<<"rules">>, C, [])]
     end || C <- maps:get(<<"containers">>, R, [])],
    Routes = maps:get(<<"routes">>, R, #{}),
    out(O, <<"\nRoutes (main table)">>),
    [out(O, [<<"  ">>, pad(G(<<"dst">>, Rt), 22), pad(case G(<<"gateway">>, Rt) of null -> <<>>; Gw -> [<<"via ">>, Gw] end, 26),
             <<"dev ">>, to_bin(G(<<"dev">>, Rt))])
     || Rt <- maps:get(<<"v4">>, Routes, []) ++ maps:get(<<"v6">>, Routes, [])],
    Ch = maps:get(<<"chains">>, R, #{}),
    out(O, <<"\nChains (policy, rules)">>),
    [begin
         out(O, [<<"  ">>, pad([Fam, <<" ">>, T, <<"/">>, G(<<"chain">>, C)], 42), pad(to_bin(G(<<"policy">>, C)), 8),
                 int(G(<<"count">>, C))]),
         [out(O, [<<"      #">>, int(G(<<"n">>, X)), <<" ">>, G(<<"raw">>, X)]) || Chains, X <- maps:get(<<"rules">>, C, [])]
     end || {Fam, K} <- [{<<"IPv4">>, <<"v4">>}, {<<"IPv6">>, <<"v6">>}],
            {T, Cs} <- lists:sort(maps:to_list(maps:get(K, Ch, #{}))), C <- Cs],
    [out(O, [<<"  nft  ">>, G(<<"family">>, N), <<" ">>, G(<<"table">>, N), <<"/">>, pad(G(<<"chain">>, N), 24),
             <<"hook ">>, to_bin(G(<<"hook">>, N)), <<"  policy ">>, to_bin(G(<<"policy">>, N))])
     || N <- maps:get(<<"nft_other">>, Ch, [])],
    ok.

step(null) -> <<>>;
step(#{<<"chain">> := C, <<"rule">> := N, <<"target">> := T}) ->
    [C, <<" ">>, case N of <<"policy">> -> <<"policy">>; _ -> [<<"#">>, to_bin(N)] end, <<" ">>, to_bin(T)].

reach(<<"internet">>) -> <<"REACHABLE FROM THE INTERNET">>;
reach(<<"probably_internet">>) -> <<"probably reachable from the internet">>;
reach(<<"blocked_in_forward">>) -> <<"blocked (FORWARD)">>;
reach(<<"local_only">>) -> <<"local only">>;
reach(<<"no_dnat">>) -> <<"no DNAT rule found">>;
reach(R) -> to_bin(R).

to_bin(null) -> <<"-">>;
to_bin(B) when is_binary(B) -> B;
to_bin(N) when is_integer(N) -> integer_to_binary(N);
to_bin(A) when is_atom(A) -> atom_to_binary(A);
to_bin(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

out(O, L) -> (maps:get(out, maps:get(io, O)))(L).
err(O, L) -> (maps:get(err, maps:get(io, O)))(L).

ask(O, Prompt, Default) ->
    case (maps:get(line, maps:get(io, O)))(iolist_to_binary(Prompt)) of
        <<>> -> Default;
        A -> A
    end.

yes(O, Q, Default) ->
    A = string:lowercase(ask(O, [Q, case Default of true -> <<" [Y/n] ">>; false -> <<" [y/N] ">> end], <<>>)),
    case A of
        <<>> -> Default;
        <<"y", _/binary>> -> true;
        _ -> false
    end.

flags([], _Known) -> #{};
flags([K, V | Rest], Known) ->
    lists:member(K, Known) orelse throw({usage, <<"unknown option ", K/binary>>}),
    (flags(Rest, Known))#{K => V};
flags([K], _) -> throw({usage, <<K/binary, " needs a value">>}).

group(S) -> iolist_to_binary(lists:join(<<" ">>, [binary:part(S, I, min(4, byte_size(S) - I)) || I <- lists:seq(0, byte_size(S) - 1, 4)])).

sev(1) -> <<"informational">>; sev(2) -> <<"low">>; sev(3) -> <<"medium">>; sev(4) -> <<"HIGH">>; sev(5) -> <<"CRITICAL">>;
sev(_) -> <<"?">>.

sev_line(BySev) ->
    case [[int(N), <<" ">>, sev(binary_to_integer(S))] || {S, N} <- lists:reverse(lists:sort(maps:to_list(BySev))), N > 0] of
        [] -> <<>>;
        L -> [<<" (">>, lists:join(<<", ">>, L), <<")">>]
    end.

pad(null, N) -> pad(<<"-">>, N);
pad(B, N) -> B1 = iolist_to_binary(B), [B1, binary:copy(<<" ">>, max(1, N - string:length(B1)))].
int(N) when is_integer(N) -> integer_to_binary(N);
int(_) -> <<"?">>.
q(B) -> uri_string:quote(binary_to_list(B)).
time(Ms) when is_integer(Ms) -> list_to_binary(calendar:system_time_to_rfc3339(Ms, [{unit, millisecond}, {offset, ""}]));
time(_) -> <<"?">>.
to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) -> L.


posture_out(R, O) ->
    case maps:get(<<"error">>, R, null) of null -> ok; E -> err(O, [<<"The last check could not read the configuration: ">>, E]) end,
    out(O, [<<"Configuration: ">>, int(map_size(maps:get(<<"facts">>, R, #{}))), <<" facts; the baseline from ">>,
            case maps:get(<<"baseline_at">>, R, null) of null -> <<"(none yet)">>; T -> time(T) end]),
    case maps:get(<<"permissions">>, R, []) of
        [] -> out(O, <<"Permissions: as they should be.">>);
        Ps ->
            out(O, [<<"Permissions wrong now (">>, int(length(Ps)), <<"):">>]),
            [out(O, [<<"  ">>, pad(sev(maps:get(<<"severity">>, P, 1)), 14), maps:get(<<"title">>, P)]) || P <- Ps]
    end,
    case maps:get(<<"scan">>, R, null) of
        #{<<"at">> := At} = Sc when At =/= null ->
            out(O, [<<"Scanned ">>, time(At), <<": ">>, int(maps:get(<<"setuid_programs">>, Sc, 0)), <<" setuid/setgid programs">>]);
        _ -> ok
    end,
    case maps:get(<<"drift">>, R, []) of
        [] -> out(O, <<"As accepted: nothing differs.">>);
        Ds ->
            out(O, [<<"Differs from the baseline (">>, int(length(Ds)), <<"):">>]),
            [out(O, [<<"  ">>, pad(sev(maps:get(<<"severity">>, D, 1)), 14), maps:get(<<"key">>, D), <<"  ">>,
                     show(maps:get(<<"from">>, D, null)), <<" -> ">>, show(maps:get(<<"to">>, D, null))]) || D <- Ds],
            out(O, <<"If it was meant: sudo antodon posture accept <fact> (or --all)">>)
    end.

show(null) -> <<"none">>;
show(V) -> to_bin(V).

target(<<"all">>) -> <<"*">>;
target(T) -> T.

holds_out(G, O) ->
    [out(O, [<<"  held              ">>, case I of <<"*">> -> <<"the whole host">>; _ -> I end,
             case maps:get(<<"reason">>, H, null) of null -> <<>>; W -> [<<": ">>, W] end,
             <<" (by ">>, to_bin(maps:get(<<"by">>, H, null)), <<")">>])
     || #{<<"instance">> := I} = H <- maps:get(<<"holds">>, G, [])],
    ok.

%% a command as root (the CLI runs under sudo): ok or {error, Output}
run_cmd(Cmd) ->
    Out = os:cmd(Cmd ++ " 2>&1; echo \"exit=$?\""),
    case string:find(Out, "exit=0") of
        nomatch -> {error, Out};
        _ -> ok
    end.

actor_line(S) ->
    Parts = [case maps:get(<<"users">>, S, []) of [] -> []; U -> [[<<"users ">>, lists:join(<<",">>, lists:sublist(U, 4))]] end,
             case maps:get(<<"paths">>, S, []) of [] -> []; P -> [[<<"paths ">>, lists:join(<<",">>, lists:sublist(P, 3))]] end,
             case maps:get(<<"ports">>, S, []) of [] -> []; Ps -> [[<<"ports ">>, lists:join(<<",">>, [int(X) || X <- lists:sublist(Ps, 6)])]] end],
    lists:join(<<"; ">>, lists:append(Parts)).
