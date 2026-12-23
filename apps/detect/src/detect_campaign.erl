%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_campaign.erl — coordinated attacks: many addresses working
%% together, each kept under the per-address thresholds (on a production server in
%% December 2026, 311 of 436 SSH attackers never made 10 failures in an
%% hour; 28 addresses tried exactly the same three user names).
%%
%% detect_rules hands over each attack attempt its base rules see
%% (observe/3): an SSH failure (with the user name), a web probe (the path),
%% an OpenVPN probe, a connection the firewall dropped (the port). Over the
%% last hour, every 30 s, four algorithms look for campaigns (evaluate/2,
%% pure):
%%
%%   dictionary   at least 5 addresses tried the same set of at least 2
%%                user names (SSH) or attack paths (web): one list, one
%%                botnet
%%   network      at least 4 attacking addresses in one /24 (IPv4) or /48
%%                (IPv6), an attacker being an address with attack-grade
%%                evidence: a closed port probed, a web attack path, a keyless
%%                OpenVPN packet, or at least 10 failed SSH logons (what the
%%                slow brute force rule calls an attack: an office's users
%%                mistyping, even 5 times in an hour, are not; found in the
%%                protection simulation); at least 8: the whole range is
%%                blocked at once
%%                (one block instead of one per address: scanner farms),
%%                never a range that overlaps a proxy's
%%   multi        one address tried at least 2 kinds of attack (SSH, mail
%%                and web logins, web attack paths, VPN, closed ports), 3
%%                attempts in all, each kind under its own threshold, one of
%%                them a probe, a web attack path or a keyless VPN packet
%%                (failed logins alone, on SSH and the web, are a user's typos)
%%   surge        distinct attacking addresses of one kind in 10 minutes at
%%                least 3 times the usual (the median of the 12 slots
%%                before) and at least 20: a distributed attack; while it
%%                lasts, its addresses with 3 attempts in the hour are its
%%                members. Only with 2 hours of history of that kind (after
%%                a start, "usual" is not known yet)
%%
%% A campaign is a finding on its component (ssh for SSH, firewall for the
%% rest), one per campaign, with its members; each member with at least 2
%% attempts (3 in a surge), seen in the last 30 minutes, not a proxy, is
%% asked to be blocked for 24 h (respond: automatic where the component's
%% policy allows it; the helper's never-block list and lock-out protection
%% apply). At most 20 block requests an evaluation, and only within the
%% guard's headroom: 30 of its hourly automatic actions are left to the
%% direct rules (brute force, port scans, ...), so blocking a campaign never
%% pauses automation (on a production server, scanner farms were whole /24s). A member
%% not asked for now is asked at a later evaluation. Members are added as
%% the campaign grows; each is asked once.
%%
%% Everything is in memory (a restart starts over: detect_rules replays the
%% last hour of events into it).
-module(detect_campaign).
-behaviour(gen_server).

-export([start_link/0, start_link/1, observe/3, status/0, attackers/0]).
-export([new/0, add/4, evaluate/2, attackers/2]).       %% pure, for tests and the fleet
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(WINDOW_MS, 3_600_000).
-define(SLOT_MS, 600_000).
-define(TICK_MS, 30_000).
-define(FRESH_MS, 1_800_000).
-define(MAX_FEATURES, 32).
-define(MAX_ADDRESSES, 50_000).
-define(MAX_REQUESTS, 20).
-define(BLOCK_HOURS, 24).
-define(GUARD_RESERVE, 30).
-define(RANGE_MIN, 8).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

%% An attack attempt: Kind ssh | web | vpn | scan, the OCSF event, and
%% whether it is a replay (stored events read back after a restart: they
%% fill the windows, nothing is asked for them alone).
-spec observe(atom(), map(), boolean()) -> ok.
observe(Kind, E, Replay) ->
    case whereis(?MODULE) of
        undefined -> ok;
        P -> gen_server:cast(P, {observe, Kind, E, Replay})
    end.

-spec status() -> map().
status() -> gen_server:call(?MODULE, status).

%% This host's attackers of the last hour, for the fleet controller: what
%% each tried here, the user names, when last.
-spec attackers() -> [map()].
attackers() ->
    case whereis(?MODULE) of
        undefined -> [];
        _ -> gen_server:call(?MODULE, attackers)
    end.

%% [#{ip, kinds => #{Kind => N}, users => [Name] (SSH, mail), features =>
%% #{Kind => [user name, path or port]}, first, last (ms)}], seen within the
%% window before Now.
-spec attackers(map(), integer()) -> [map()].
attackers(#{ips := Ips}, Now) ->
    [#{ip => Ip, kinds => K, first => F, last => L, features => Fs,
       users => lists:usort(maps:get(ssh, Fs, []) ++ maps:get(mail, Fs, []))}
     || {Ip, #{kinds := K, first := F, last := L, features := Fs}} <- maps:to_list(Ips), L > Now - ?WINDOW_MS].

%% -- the pure part ------------------------------------------------------------------

%% #{ips => #{Ip => #{first, last, kinds => #{Kind => N}, features => #{Kind => [F]}}},
%%   slots => #{Kind => #{Slot => #{Ip => true}}}}
new() -> #{ips => #{}, slots => #{}, since => #{}}.

%% One attempt at time T (ms) from Ip, with its feature (user name, path,
%% port) or undefined.
-spec add(map(), atom(), map(), integer()) -> map().
add(#{ips := Ips, slots := Slots} = S0, Kind, Attempt, T) ->
    Since = maps:get(since, S0, #{}),
    S = S0#{since => Since#{Kind => min(T, maps:get(Kind, Since, T))}},
    Ip = maps:get(ip, Attempt),
    F = maps:get(feature, Attempt, undefined),
    A0 = maps:get(Ip, Ips, #{first => T, last => T, kinds => #{}, features => #{}}),
    Fs0 = maps:get(Kind, maps:get(features, A0), []),
    Fs = case F =:= undefined orelse lists:member(F, Fs0) orelse length(Fs0) >= ?MAX_FEATURES of
        true -> Fs0;
        false -> [F | Fs0]
    end,
    A = A0#{first := min(T, maps:get(first, A0)), last := max(T, maps:get(last, A0)),
            kinds := maps:update_with(Kind, fun(N) -> N + 1 end, 1, maps:get(kinds, A0)),
            features := (maps:get(features, A0))#{Kind => Fs}},
    Slot = T div ?SLOT_MS,
    KS = maps:get(Kind, Slots, #{}),
    S#{ips := Ips#{Ip => A}, slots := Slots#{Kind => KS#{Slot => (maps:get(Slot, KS, #{}))#{Ip => true}}}}.

%% The campaigns now, and the state pruned to the window:
%% {[#{key, type, kind, title, detail, component, members => [{Ip, Attempts}]}], State}
-spec evaluate(map(), integer()) -> {[map()], map()}.
evaluate(S0, Now) ->
    S = prune(S0, Now),
    Ips = maps:get(ips, S),
    Cs = dictionary(Ips) ++ network(Ips) ++ multi(Ips) ++ surge(S, Now),
    {Cs, S}.

prune(#{ips := Ips, slots := Slots} = S, Now) ->
    Keep = maps:filter(fun(_, #{last := L}) -> L > Now - ?WINDOW_MS end, Ips),
    Ips1 = case map_size(Keep) > ?MAX_ADDRESSES of
        true -> maps:from_list(lists:sublist(lists:sort(fun({_, A}, {_, B}) -> maps:get(last, A) >= maps:get(last, B) end,
                                                        maps:to_list(Keep)), ?MAX_ADDRESSES));
        false -> Keep
    end,
    Oldest = (Now - 13 * ?SLOT_MS) div ?SLOT_MS,
    #{ips => Ips1, slots => maps:map(fun(_, KS) -> maps:filter(fun(Slot, _) -> Slot >= Oldest end, KS) end, Slots),
      since => maps:get(since, S, #{})}.

attempts(#{kinds := K}) -> lists:sum(maps:values(K)).
attempts(#{kinds := K}, Kind) -> maps:get(Kind, K, 0).

%% the same set of at least 2 user names / paths from at least 5 addresses
dictionary(Ips) ->
    lists:append([begin
        Groups = maps:groups_from_list(fun({_, Set}) -> Set end, fun({Ip, _}) -> Ip end,
                     [{Ip, lists:sort(Fs)} || {Ip, #{features := #{Kind := Fs}}} <- maps:to_list(Ips), length(Fs) >= 2]),
        [campaign(<<"dictionary">>, Kind, iolist_to_binary([atom_to_binary(Kind), $:, hash(Set)]),
                  title_dict(Kind, length(Members), Set), detail_dict(Kind, Set),
                  [{Ip, attempts(maps:get(Ip, Ips), Kind)} || Ip <- Members], 2)
         || {Set, Members} <- maps:to_list(Groups), length(Members) >= 5]
     end || Kind <- [ssh, web, mail]]).

%% at least 4 attacking addresses in one /24 or /48
network(Ips) ->
    Attackers = [Ip || {Ip, A} <- maps:to_list(Ips), attacker(A)],
    Groups = maps:groups_from_list(fun prefix/1, fun(Ip) -> Ip end, Attackers),
    [campaign(<<"network">>, any, P, <<"Coordinated attack from one network: ", (integer_to_binary(length(Ms)))/binary,
                                      " addresses in ", P/binary>>,
              <<"Several attacking addresses in the same network within the hour: one operator, or one compromised "
                "network. Each address is blocked, not the whole range.">>,
              [{Ip, attempts(maps:get(Ip, Ips))} || Ip <- Ms], 2)
     || {P, Ms} <- maps:to_list(Groups), P =/= undefined, length(Ms) >= 4].

%% attack-grade evidence: a probe, a web attack path, a keyless VPN packet;
%% or at least 10 failed logins (SSH, mail, web: a few are typos)
attacker(#{kinds := K}) ->
    maps:size(maps:without([ssh, mail, weblogin], K)) > 0 orelse
        lists:sum([maps:get(C, K, 0) || C <- [ssh, mail, weblogin]]) >= 10.

%% one address, at least 2 kinds of attack, 3 attempts in all
multi(Ips) ->
    [campaign(<<"multi">>, any, Ip,
              <<"One address attacking several services: ", Ip/binary>>,
              iolist_to_binary([<<"Within the hour this address tried ">>,
                                lists:join(<<", ">>, [[kind_name(K), <<" (">>, integer_to_binary(N), <<")">>]
                                                      || {K, N} <- lists:sort(maps:to_list(Ks))]),
                                <<": each under its own threshold, together an attack.">>]),
              [{Ip, attempts(A)}], 3)
     || {Ip, #{kinds := Ks} = A} <- maps:to_list(Ips), map_size(Ks) >= 2, attempts(A) >= 3,
        map_size(maps:without([ssh, mail, weblogin], Ks)) >= 1].

%% distinct addresses of one kind in this 10-minute slot: 3x the median of the
%% 12 before, and at least 20
surge(#{ips := Ips, slots := Slots} = S, Now) ->
    Cur = Now div ?SLOT_MS,
    Since = maps:get(since, S, #{}),
    lists:append([begin
        N = map_size(maps:get(Cur, KS, #{})),
        Before = lists:sort([map_size(maps:get(Sl, KS, #{})) || Sl <- lists:seq(Cur - 12, Cur - 1)]),
        Median = lists:nth(7, Before),
        Known = Now - maps:get(Kind, Since, Now) >= 2 * ?WINDOW_MS,
        case Known andalso N >= 20 andalso N >= 3 * max(Median, 1) of
            true ->
                [campaign(<<"surge">>, Kind, iolist_to_binary([atom_to_binary(Kind), $:, integer_to_binary(Cur)]),
                          iolist_to_binary([<<"Distributed ">>, short_name(Kind), <<" attack: ">>, integer_to_binary(N),
                                            <<" addresses in 10 minutes (usually ">>, integer_to_binary(Median), <<")">>]),
                          <<"Many more addresses than usual attack at once, each of them slowly: a botnet spreading one attack "
                            "over its members. While it lasts, its addresses with 3 attempts in the hour are blocked.">>,
                          [{Ip, attempts(A, Kind)} || {Ip, A} <- maps:to_list(Ips), attempts(A, Kind) > 0], 3)];
            false -> []
        end
     end || {Kind, KS} <- maps:to_list(Slots)]).

campaign(Type, Kind, Id, Title, Detail, Members, Min) ->
    #{key => <<"campaign:", Type/binary, ":", Id/binary>>, type => Type, kind => Kind, title => Title, detail => Detail,
      component => case Kind of ssh -> <<"ssh">>; _ -> <<"firewall">> end,
      members => lists:sort([{Ip, N} || {Ip, N} <- Members]), min_attempts => Min}.

title_dict(ssh, N, Set) ->
    iolist_to_binary([<<"Coordinated SSH attack: ">>, integer_to_binary(N), <<" addresses share one password list (">>,
                      lists:join(<<", ">>, lists:sublist(Set, 6)), case length(Set) > 6 of true -> <<", ...">>; false -> <<>> end,
                      <<")">>]);
title_dict(mail, N, Set) ->
    iolist_to_binary([<<"Coordinated mail login attack: ">>, integer_to_binary(N), <<" addresses share one account list (">>,
                      lists:join(<<", ">>, lists:sublist(Set, 6)), case length(Set) > 6 of true -> <<", ...">>; false -> <<>> end,
                      <<")">>]);
title_dict(web, N, Set) ->
    iolist_to_binary([<<"Coordinated web scan: ">>, integer_to_binary(N), <<" addresses probe the same paths (">>,
                      lists:join(<<", ">>, lists:sublist(Set, 4)), case length(Set) > 4 of true -> <<", ...">>; false -> <<>> end,
                      <<")">>]).

detail_dict(ssh, Set) ->
    iolist_to_binary([<<"These addresses tried exactly the same user names (">>, lists:join(<<", ">>, Set),
                      <<"): one list, one operator. Each stays under the per-address limits.">>]);
detail_dict(mail, Set) ->
    iolist_to_binary([<<"These addresses tried exactly the same mail accounts (">>, lists:join(<<", ">>, Set),
                      <<"): one list, one operator. Each stays under the per-address limits.">>]);
detail_dict(web, Set) ->
    iolist_to_binary([<<"These addresses asked for exactly the same attack paths (">>, lists:join(<<", ">>, Set),
                      <<"): one scanner run from many addresses.">>]).

short_name(ssh) -> <<"SSH">>;
short_name(web) -> <<"web">>;
short_name(vpn) -> <<"OpenVPN">>;
short_name(scan) -> <<"port scanning">>;
short_name(mail) -> <<"mail login">>;
short_name(weblogin) -> <<"web login">>;
short_name(K) -> atom_to_binary(K).

kind_name(ssh) -> <<"SSH logons">>;
kind_name(web) -> <<"web probes">>;
kind_name(vpn) -> <<"OpenVPN probes">>;
kind_name(scan) -> <<"closed ports">>;
kind_name(mail) -> <<"mail logins">>;
kind_name(weblogin) -> <<"web logins">>;
kind_name(K) -> atom_to_binary(K).

hash(Set) -> binary:encode_hex(binary:part(crypto:hash(sha256, term_to_binary(Set)), 0, 6), lowercase).

%% "203.0.113.5" → "203.0.113.0/24"; "2001:db8:1::5" → "2001:db8:1::/48"
prefix(Ip) ->
    case inet:parse_strict_address(binary_to_list(Ip)) of
        {ok, {A, B, C, _}} -> iolist_to_binary([inet:ntoa({A, B, C, 0}), "/24"]);
        {ok, {A, B, C, _, _, _, _, _}} -> iolist_to_binary([inet:ntoa({A, B, C, 0, 0, 0, 0, 0}), "/48"]);
        _ -> undefined
    end.

%% -- the process --------------------------------------------------------------------

init(Opts) ->
    erlang:send_after(?TICK_MS, self(), tick),
    {ok, #{w => new(), asked => #{}, seen => #{}, last => [], request => maps:get(request, Opts, fun request/3),
           headroom => maps:get(headroom, Opts, fun headroom/0)}}.

handle_call(status, _From, #{w := #{ips := Ips}, last := L} = S) ->
    {reply, #{addresses => map_size(Ips), campaigns => L}, S};
handle_call(attackers, _From, #{w := W} = S) ->
    {reply, attackers(W, erlang:system_time(millisecond)), S}.

handle_cast({observe, Kind, E, _Replay}, #{w := W} = S) ->
    case attempt(Kind, E) of
        {ok, A, T} -> {noreply, S#{w := add(W, Kind, A, T)}};
        skip -> {noreply, S}
    end;
handle_cast(_Msg, S) -> {noreply, S}.

handle_info(tick, S) ->
    erlang:send_after(?TICK_MS, self(), tick),
    {noreply, try act(S, erlang:system_time(millisecond))
              catch C:E:St -> logger:error("[detect_campaign] ~0p:~0p ~0p", [C, E, St]), S
              end};
handle_info(_Msg, S) -> {noreply, S}.

terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% An OCSF event as an attempt: its source, feature and time.
attempt(Kind, E) ->
    Ip = get_in([<<"src_endpoint">>, <<"ip">>], E),
    T = case maps:get(<<"time">>, E, undefined) of X when is_integer(X) -> X; _ -> erlang:system_time(millisecond) end,
    F = case Kind of
        ssh -> get_in([<<"user">>, <<"name">>], E);
        mail -> get_in([<<"user">>, <<"name">>], E);
        web -> get_in([<<"url">>, <<"path">>], E);
        scan -> get_in([<<"dst_endpoint">>, <<"port">>], E);
        _ -> undefined
    end,
    case is_binary(Ip) of
        true -> {ok, #{ip => Ip, feature => case F of null -> undefined; <<"unknown">> -> undefined; _ -> F end}, T};
        false -> skip
    end.

get_in([], V) -> V;
get_in([K | Ks], M) when is_map(M) -> get_in(Ks, maps:get(K, M, null));
get_in(_, _) -> null.

act(#{w := W0, asked := Asked0, seen := Seen0, request := Req} = S, Now) ->
    {Cs, W} = evaluate(W0, Now),
    Ips = maps:get(ips, W),
    Headroom = maps:get(headroom, S, fun headroom/0),
    Room = min(?MAX_REQUESTS, Headroom()),
    {Asked, Seen, _Left} = lists:foldl(fun(C, Acc) -> one(C, Ips, Now, Req, Acc) end, {Asked0, Seen0, Room}, Cs),
    %% forget what is older than the window
    S#{w := W, asked := maps:filter(fun(_, T) -> T > Now - ?WINDOW_MS * 24 end, Asked),
       seen := maps:filter(fun(_, T) -> T > Now - ?WINDOW_MS end, Seen),
       last := [(maps:with([key, title, type], C))#{size => length(maps:get(members, C))} || C <- Cs]}.

%% a network with RANGE_MIN or more attackers: the range at once (one request),
%% its members marked asked; never a proxy's range
one(#{type := <<"network">>, key := <<"campaign:network:", Range/binary>> = Key, component := Inst, members := Ms} = C,
    Ips, Now, Req, {Asked, Seen, Left})
  when length(Ms) >= ?RANGE_MIN, Left > 0 ->
    case {maps:is_key(Range, Asked), detect_proxies:overlaps(Range)} of
        %% blocked already: it covers the newcomers too
        {true, _} -> {Asked, Seen#{Key => max(length(Ms), maps:get(Key, Seen, 0))}, Left};
        {false, true} -> one(C#{type := <<"network-members">>}, Ips, Now, Req, {Asked, Seen, Left});
        {false, false} ->
            Seen1 = case maps:get(Key, Seen, 0) of
                Old when Old >= length(Ms) -> Seen;
                _ -> raise(Inst, Key, C#{detail := <<(maps:get(detail, C))/binary, " With ", (integer_to_binary(length(Ms)))/binary,
                                                       " attackers the whole range ", Range/binary, " is blocked at once.">>}),
                     Seen#{Key => length(Ms)}
            end,
            Req(Inst, Range, #{key => Key, title => maps:get(title, C)}),
            Members = maps:from_list([{Ip, Now} || {Ip, _} <- Ms]),
            {maps:merge(Members, Asked#{Range => Now}), Seen1, Left - 1}
    end;
one(#{key := Key, component := Inst, title := Title, members := Ms, min_attempts := Min} = C, Ips, Now, Req, {Asked, Seen, Left}) ->
    %% the finding: raised when the campaign is new or grew
    Size = length(Ms),
    Seen1 = case maps:get(Key, Seen, 0) of
        Old when Old >= Size -> Seen;
        _ -> raise(Inst, Key, C), Seen#{Key => Size}
    end,
    Want = [Ip || {Ip, N} <- Ms, N >= Min, not maps:is_key(Ip, Asked),
                  maps:get(last, maps:get(Ip, Ips, #{last => 0})) > Now - ?FRESH_MS,
                  not detect_proxies:is_proxy(Ip)],
    Now1 = lists:sublist(Want, Left),
    [Req(Inst, Ip, #{key => Key, title => Title}) || Ip <- Now1],
    {maps:merge(Asked, maps:from_list([{Ip, Now} || Ip <- Now1])), Seen1, Left - length(Now1)}.

raise(Inst, Key, #{title := T, detail := D, members := Ms}) ->
    Shown = lists:sublist(Ms, 50),
    Desc = iolist_to_binary([D, <<"\n\nMembers (address: attempts):\n">>,
                             [[<<"  ">>, Ip, <<": ">>, integer_to_binary(N), <<"\n">>] || {Ip, N} <- Shown],
                             case length(Ms) > 50 of true -> [<<"  ... and ">>, integer_to_binary(length(Ms) - 50), <<" more\n">>]; false -> <<>> end]),
    Fields = #{kind => finding, title => T, description => Desc, severity_id => 4, confidence => 80,
               evidence => [],
               data => #{detection => #{id => <<"campaign">>, kind => campaign}, entity => Key,
                         attack => #{tactic => <<"credential_access">>}, members => length(Ms)}},
    case whereis(eagent_monitor) =/= undefined andalso catch eagent_monitor:raise(Inst, Key, Fields) of
        {ok, _} -> ok;
        false -> ok;
        Other -> logger:warning("[detect_campaign] cannot raise ~s: ~0p", [Key, Other])
    end.

%% Automatic actions the guard still allows this hour, less the reserve for the
%% direct rules (no guard: the cap alone).
headroom() ->
    case catch respond_guard:status() of
        #{kill_switch := true} -> ?MAX_REQUESTS;     %% nothing runs automatically: requests become approvals
        #{automatic_last_hour := N, limit_per_hour := L} -> max(0, L - ?GUARD_RESERVE - N);
        _ -> ?MAX_REQUESTS
    end.

request(Inst, Ip, #{key := Key, title := Title}) ->
    R = #{instance => Inst, action => <<"block_ip">>, origin => detect, finding => Key,
          params => #{<<"ip">> => Ip, <<"ttl_s">> => ?BLOCK_HOURS * 3600}, reason => Title},
    case catch respond:request(R) of
        {ok, #{status := St}} -> logger:notice("[detect_campaign] block_ip for ~s (~s): ~s", [Ip, Key, St]);
        Other -> logger:warning("[detect_campaign] cannot request block_ip for ~s: ~0p", [Ip, Other])
    end.
