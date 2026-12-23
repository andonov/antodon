%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_actors.erl — attackers who come back from other addresses, and
%% what points to where they come from (docs/actors.md).
%%
%% detect_rules hands over each attack attempt (observe/3), as to
%% detect_campaign. Stored events replayed at a start teach the actors but
%% never raise a finding or ask for a block; waves are cut by the attempts'
%% own times, so a restart is not a wave. Per address a fingerprint (detect_actor_fp) gathers what
%% it tries and how. Every minute, an address with enough attempts joins the
%% actor whose fingerprint it matches (two independent features at least:
%% a shared public list alone never decides), or, an attacker by its own
%% evidence, starts a new one. An actor is kept 90 days, with every address
%% it used.
%%
%%   waves      activity after 6 hours of quiet is a new wave. An actor back
%%              for a second wave or more is a finding (actor:<id>:wave:<n>),
%%              and its new addresses are asked to be blocked at once (24 h,
%%              respond: the component's policy and the guard decide), before
%%              they reach a threshold of their own
%%   sources    what points to where an actor comes from, each with its
%%              confidence; one server cannot see past the address that
%%              reaches it, so these are indicators, not an origin:
%%                download servers  hosts its requests tell a victim to fetch
%%                                  from (high: its own infrastructure)
%%                scanners          addresses that probed the ports its wave
%%                                  then attacked, in the 2 hours before
%%                                  (medium: often the operator's)
%%                first address     its earliest (low: sometimes a test from
%%                                  the operator's own machine)
%%                networks          the /24s most of its addresses come from
%%                                  (low)
%%              A download server is a finding of its own (actor:<id>:payload).
-module(detect_actors).
-behaviour(gen_server).

-export([start_link/0, start_link/1, observe/3, actors/0, actor/1, assign/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TICK_MS, 60_000).
-define(MIN_ATTEMPTS, 5).            %% before an address is compared
-define(NEW_ACTOR_ATTEMPTS, 10).     %% an attacker that matches none starts an actor
-define(WAVE_GAP_MS, 6 * 3_600_000).
-define(KEEP_MS, 90 * 86_400_000).
-define(PROFILE_MS, 24 * 3_600_000).
-define(RECON_MS, 2 * 3_600_000).
-define(FRESH_MS, 30 * 60_000).      %% only what was live in the last 30 minutes is acted on
-define(MAX_ACTORS, 2000).
-define(MAX_PROFILES, 50_000).
-define(MAX_ADDRESSES, 2000).        %% kept per actor

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

-spec observe(atom(), map(), boolean()) -> ok.
observe(Kind, E, Replay) ->
    case whereis(?MODULE) of
        undefined -> ok;
        P -> gen_server:cast(P, {observe, Kind, E, Replay})
    end.

%% Every actor, the most recent first: [summary]
-spec actors() -> [map()].
actors() -> gen_server:call(?MODULE, actors, 30_000).

-spec actor(binary()) -> {ok, map()} | not_found.
actor(Id) -> gen_server:call(?MODULE, {actor, Id}, 30_000).

%% -- gen_server ----------------------------------------------------------------------------

init(Opts) ->
    File = case maps:get(dir, Opts, catch respond:state_dir()) of
        D when is_list(D) -> filename:join(D, "detect_actors.term");
        _ -> undefined
    end,
    Saved = case File =/= undefined andalso file:read_file(File) of
        {ok, B} -> try binary_to_term(B, [safe]) catch _:_ -> #{} end;
        _ -> #{}
    end,
    _ = erlang:send_after(maps:get(tick_ms, Opts, ?TICK_MS), self(), tick),
    {ok, #{file => File, profiles => #{}, actors => maps:get(actors, Saved, #{}), next => maps:get(next, Saved, 1),
           tick => maps:get(tick_ms, Opts, ?TICK_MS),
           raise => maps:get(raise, Opts, fun raise/3), request => maps:get(request, Opts, fun request/3),
           now => maps:get(now, Opts, fun() -> erlang:system_time(millisecond) end)}}.

handle_call(actors, _From, #{actors := As} = S) ->
    {reply, [public(A, false) || A <- lists:sort(fun(X, Y) -> maps:get(last, X) >= maps:get(last, Y) end, maps:values(As))], S};
handle_call({actor, Id}, _From, #{actors := As} = S) ->
    {reply, case maps:find(Id, As) of {ok, A} -> {ok, public(A, true)}; error -> not_found end, S};
handle_call(tick, _From, S) -> {reply, ok, tick(S)}.

handle_cast({observe, Kind, E, Replay}, #{profiles := Ps} = S) ->
    case get_in([<<"src_endpoint">>, <<"ip">>], E) of
        Ip when is_binary(Ip) ->
            T = time(E, S),
            P0 = maps:get(Ip, Ps, #{fp => detect_actor_fp:new(), first => T, last => T, actor => undefined, live => false}),
            F = detect_actor_fp:add(Kind, E, Ip, maps:get(fp, P0)),
            {noreply, S#{profiles := Ps#{Ip => P0#{fp := F, first := min(T, maps:get(first, P0)), last := max(T, maps:get(last, P0)),
                                                   live := maps:get(live, P0) orelse not Replay}}}};
        _ -> {noreply, S}
    end;
handle_cast(_, S) -> {noreply, S}.

handle_info(tick, #{tick := T} = S) ->
    erlang:send_after(T, self(), tick),
    {noreply, try tick(S) catch C:R:St -> logger:error("[detect_actors] ~0p:~0p ~0p", [C, R, St]), S end};
handle_info(_, S) -> {noreply, S}.

terminate(_, S) -> _ = save(S), ok.
code_change(_, S, _) -> {ok, S}.

%% -- a tick: assign, waves, sources ---------------------------------------------------------------

tick(#{profiles := Ps0, actors := As0, now := NowF} = S0) ->
    Now = NowF(),
    Ps = prune_profiles(Ps0, Now),
    Ready = [{Ip, P} || {Ip, #{actor := undefined, fp := #{n := N}} = P} <- maps:to_list(Ps), N >= ?MIN_ATTEMPTS],
    {Ps1, As1, Next, Events} =
        lists:foldl(fun({Ip, P}, {PAcc, AAcc, NAcc, EvAcc}) ->
                        case assign(P, AAcc, NAcc) of
                            none -> {PAcc, AAcc, NAcc, EvAcc};
                            {Id, AAcc1, NAcc1, Why} ->
                                {A, Ev} = join(maps:get(Id, AAcc1), Ip, P, PAcc),
                                %% acted on only if live, and lately (a replay teaches, it does not act)
                                Live = maps:get(live, P, true) andalso maps:get(last, P) > Now - ?FRESH_MS,
                                {PAcc#{Ip := P#{actor := Id}}, AAcc1#{Id := A}, NAcc1,
                                 case Live of true -> [Ev#{why => Why} | EvAcc]; false -> EvAcc end}
                        end
                    end, {Ps, As0, maps:get(next, S0), []}, Ready),
    S1 = S0#{profiles := Ps1, actors := prune_actors(As1, Now), next := Next},
    S2 = lists:foldl(fun(Ev, Acc) -> act(Ev, Acc) end, S1, lists:reverse(Events)),
    case Events of [] -> S2; _ -> save(S2) end.

%% The actor an address belongs to (pure): {Id, Actors, Next, Why} | none.
%% The best match among the actors; else a new actor for an attacker by its
%% own evidence.
-spec assign(map(), map(), pos_integer()) -> {binary(), map(), pos_integer(), [binary()]} | none.
assign(#{fp := F}, Actors, Next) ->
    Scored = [{maps:get(score, Sim), Id, Sim} || {Id, #{fp := AF}} <- maps:to_list(Actors),
                                                  detect_actor_fp:match(F, AF), Sim <- [detect_actor_fp:similarity(F, AF)]],
    case lists:reverse(lists:sort(Scored)) of
        [{_, Id, Sim} | _] -> {Id, Actors, Next, detect_actor_fp:evidence(Sim)};
        [] ->
            case attacker(F) of
                true ->
                    Id = iolist_to_binary(["A-", integer_to_binary(Next)]),
                    {Id, Actors#{Id => #{id => Id, fp => detect_actor_fp:new(), first => undefined, last => 0,
                                         addresses => #{}, waves => [], recon => [], payload_seen => []}},
                     Next + 1, []};
                false -> none
            end
    end.

%% attack-grade evidence (a probe, a web attack path, a keyless VPN packet),
%% or enough failed logins
attacker(#{kinds := K, n := N}) ->
    maps:size(maps:without([ssh, mail, weblogin], K)) > 0 orelse N >= ?NEW_ACTOR_ATTEMPTS.

%% An address joins: the actor's fingerprint, its addresses, its waves (by
%% the attempts' own times: a new wave when it began 6 hours or more after
%% the last wave's last attempt).
join(#{fp := AF, addresses := Addrs, waves := Ws} = A, Ip, #{fp := F, first := First, last := PLast} = _P, Profiles) ->
    {Ws1, NewWave} = case Ws of
        [] -> {[#{start => First, last => PLast, addresses => 1}], true};
        [#{last := WL} = W | Rest] when First - WL > ?WAVE_GAP_MS ->
            {[#{start => First, last => PLast, addresses => 1}, W | Rest], true};
        [#{addresses := N} = W | Rest] -> {[W#{last := max(PLast, maps:get(last, W)), addresses := N + 1} | Rest], false}
    end,
    A1 = A#{fp := detect_actor_fp:merge(AF, F),
            first := case maps:get(first, A) of undefined -> First; F0 -> min(F0, First) end,
            last := max(maps:get(last, A), PLast),
            addresses := cap_addresses(Addrs#{Ip => #{first => First, last => PLast, attempts => maps:get(n, F)}}),
            waves := lists:sublist(Ws1, 50)},
    A2 = case NewWave of true -> A1#{recon := recon(A1, Profiles)}; false -> A1 end,
    {A2, #{actor => maps:get(id, A), ip => Ip, new_wave => NewWave, wave => length(Ws1)}}.

%% Scanners: addresses that only probed, in the 2 hours before the wave,
%% ports the actor attacks (its kinds' ports, and the ports it probed).
recon(#{fp := #{kinds := K, ports := Ps}, waves := [#{start := Start} | _]} = A, Profiles) ->
    Targets = lists:usort(Ps ++ lists:append([kind_ports(Kd) || Kd <- maps:keys(K)])),
    Cands = [#{ip => Ip, at => maps:get(first, P), ports => [X || X <- maps:get(ports, F), lists:member(X, Targets)]}
             || {Ip, #{fp := #{kinds := PK} = F} = P} <- maps:to_list(Profiles),
                maps:keys(PK) =:= [scan], maps:get(first, P) >= Start - ?RECON_MS, maps:get(first, P) =< Start,
                not maps:is_key(Ip, maps:get(addresses, A))],
    lists:sublist([C || #{ports := [_ | _]} = C <- Cands], 10) ++ maps:get(recon, A, []).

kind_ports(ssh) -> [22];
kind_ports(web) -> [80, 443];
kind_ports(weblogin) -> [80, 443];
kind_ports(mail) -> [25, 465, 587, 993, 995];
kind_ports(vpn) -> [1194];
kind_ports(_) -> [].

%% -- acting on what was learned ----------------------------------------------------------------------

act(#{actor := Id, ip := Ip, new_wave := NewWave, wave := Wave}, #{actors := As, raise := Raise, request := Req} = S) ->
    #{fp := F, addresses := Addrs, payload_seen := Seen} = A = maps:get(Id, As),
    Back = Wave >= 2,
    _ = NewWave andalso Back andalso
        Raise(<<"firewall">>, iolist_to_binary([<<"actor:">>, Id, <<":wave:">>, integer_to_binary(Wave)]),
              #{kind => finding, severity_id => 3, confidence => 70,
                title => iolist_to_binary([<<"Attacker ">>, Id, <<" is back: wave ">>, integer_to_binary(Wave), <<", ">>,
                                           integer_to_binary(map_size(Addrs)), <<" addresses so far">>]),
                description => describe(A)}),
    %% a known, returning actor's new address: blocked before its own threshold
    _ = Back andalso Req(<<"firewall">>, Ip, iolist_to_binary([<<"attacker ">>, Id, <<" (wave ">>, integer_to_binary(Wave), <<")">>])),
    %% a download server seen for the first time
    New = [H || H <- maps:keys(maps:get(payload, F)), not lists:member(H, Seen)],
    _ = New =/= [] andalso
        Raise(<<"firewall">>, <<"actor:", Id/binary, ":payload">>,
              #{kind => finding, severity_id => 4, confidence => 80,
                title => iolist_to_binary([<<"Attacker ">>, Id, <<"'s download servers: ">>, lists:join(<<", ">>, lists:sublist(New, 5))]),
                description => iolist_to_binary(
                    [<<"Requests from ">>, Id, <<" tell this server to fetch code from ">>, lists:join(<<", ">>, New),
                     <<". A download server is the attacker's own infrastructure, not a victim relaying traffic: ">>,
                     <<"block it outbound (sudo antodon block <address> both) and report it to its network's abuse contact.">>])}),
    S#{actors := As#{Id := A#{payload_seen := lists:usort(Seen ++ New)}}}.

describe(#{id := Id, fp := F, addresses := Addrs, waves := Ws} = A) ->
    Sum = detect_actor_fp:summary(F),
    iolist_to_binary(
      [Id, <<" has come in ">>, integer_to_binary(length(Ws)), <<" waves since ">>, iso(maps:get(first, A)),
       <<", from ">>, integer_to_binary(map_size(Addrs)), <<" addresses. Recognised by what it does, not where from">>,
       case maps:get(users, Sum) of [] -> <<>>; U -> [<<"; user names: ">>, lists:join(<<", ">>, lists:sublist(U, 5))] end,
       case maps:get(paths, Sum) of [] -> <<>>; P -> [<<"; paths: ">>, lists:join(<<", ">>, lists:sublist(P, 4))] end,
       <<". Where it points to: GET /api/v1/actors/">>, Id, <<" (sudo antodon actor ">>, Id, <<").">>]).

%% -- what is shown ----------------------------------------------------------------------------------

public(#{id := Id, fp := F, addresses := Addrs, waves := Ws, first := First, last := Last} = A, Full) ->
    Base = #{id => Id, first => First, last => Last, addresses => map_size(Addrs), waves => length(Ws),
             summary => detect_actor_fp:summary(F)},
    case Full of
        false -> Base;
        true ->
            Base#{address_list => [#{ip => Ip, first => Fi, last => La, attempts => N}
                                   || {Ip, #{first := Fi, last := La, attempts := N}} <- lists:sort(maps:to_list(Addrs))],
                  wave_list => lists:reverse(Ws),
                  sources => sources(A)}
    end.

%% What points to where it comes from, the strongest first.
sources(#{fp := F, addresses := Addrs, recon := Recon}) ->
    Payload = [#{kind => download_server, confidence => high, value => H,
                 why => <<"its requests tell a victim to fetch code from it: the attacker's own infrastructure">>}
               || H <- maps:keys(maps:get(payload, F))],
    Scan = [#{kind => scanner, confidence => medium, value => Ip, ports => Ps,
              why => <<"it probed the ports this wave then attacked, in the 2 hours before">>}
            || #{ip := Ip, ports := Ps} <- lists:sublist(Recon, 10)],
    First = case lists:sort([{Fi, Ip} || {Ip, #{first := Fi}} <- maps:to_list(Addrs)]) of
        [{_, Ip} | _] -> [#{kind => first_address, confidence => low, value => Ip,
                            why => <<"its earliest address: sometimes a test from the operator's own machine">>}];
        [] -> []
    end,
    Nets = maps:groups_from_list(fun(Ip) -> net(Ip) end, maps:keys(Addrs)),
    Top = lists:sublist(lists:reverse(lists:sort([{length(L), N} || {N, L} <- maps:to_list(Nets), N =/= undefined])), 3),
    NetS = [#{kind => network, confidence => low, value => N, addresses => C,
              why => <<"many of its addresses are in this network">>} || {C, N} <- Top, C >= 2],
    Payload ++ Scan ++ First ++ NetS.

%% -- housekeeping ----------------------------------------------------------------------------------

prune_profiles(Ps, Now) ->
    Keep = maps:filter(fun(_, #{last := L}) -> L > Now - ?PROFILE_MS; (_, _) -> false end, Ps),
    case map_size(Keep) > ?MAX_PROFILES of
        false -> Keep;
        true -> maps:from_list(lists:sublist(lists:sort(fun({_, A}, {_, B}) -> maps:get(last, A) >= maps:get(last, B) end,
                                                        maps:to_list(Keep)), ?MAX_PROFILES))
    end.

prune_actors(As, Now) ->
    Keep = maps:filter(fun(_, #{last := L}) -> L > Now - ?KEEP_MS end, As),
    case map_size(Keep) > ?MAX_ACTORS of
        false -> Keep;
        true -> maps:from_list(lists:sublist(lists:sort(fun({_, A}, {_, B}) -> maps:get(last, A) >= maps:get(last, B) end,
                                                        maps:to_list(Keep)), ?MAX_ACTORS))
    end.

cap_addresses(M) when map_size(M) =< ?MAX_ADDRESSES -> M;
cap_addresses(M) ->
    maps:from_list(lists:sublist(lists:sort(fun({_, A}, {_, B}) -> maps:get(last, A) >= maps:get(last, B) end,
                                            maps:to_list(M)), ?MAX_ADDRESSES)).

save(#{file := undefined} = S) -> S;
save(#{file := File, actors := As, next := N} = S) ->
    Tmp = File ++ ".tmp",
    case filelib:ensure_dir(File) =:= ok andalso file:write_file(Tmp, term_to_binary(#{actors => As, next => N})) =:= ok
             andalso file:rename(Tmp, File) of
        ok -> ok;
        Err -> logger:error("[detect_actors] cannot save ~s: ~0p", [File, Err])
    end,
    S.

raise(Inst, Key, Fields) ->
    case whereis(eagent_monitor) of
        undefined -> ok;
        _ -> eagent_monitor:raise(Inst, Key, Fields)
    end.

request(Inst, Ip, Reason) ->
    case catch respond:request(#{instance => Inst, action => <<"block_ip">>, origin => detect,
                                 params => #{<<"ip">> => Ip, <<"ttl_s">> => 86_400}, reason => Reason}) of
        {ok, #{status := St}} -> logger:notice("[detect_actors] block ~s (~s): ~s", [Ip, Reason, St]);
        Other -> logger:warning("[detect_actors] cannot request a block of ~s: ~0p", [Ip, Other])
    end.

net(Ip) ->
    case inet:parse_address(binary_to_list(Ip)) of
        {ok, {A, B, C, _}} -> iolist_to_binary(io_lib:format("~b.~b.~b.0/24", [A, B, C]));
        _ -> undefined
    end.

iso(undefined) -> <<"?">>;
iso(T) -> list_to_binary(calendar:system_time_to_rfc3339(T, [{unit, millisecond}, {offset, "Z"}])).

time(E, #{now := NowF}) ->
    case maps:get(<<"time">>, E, undefined) of
        T when is_integer(T) -> T;
        _ -> NowF()
    end.

get_in([], V) -> V;
get_in([K | Ks], M) when is_map(M) -> get_in(Ks, maps:get(K, M, null));
get_in(_, _) -> null.
