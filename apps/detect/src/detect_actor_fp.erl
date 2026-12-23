%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_actor_fp.erl — what an attacker looks like, whatever address it
%% comes from (pure; detect_actors keeps the actors).
%%
%% A fingerprint (new/0, add/4) gathers an address's attempts:
%%   creds    the user names it tried (SSH, mail)
%%   paths    the web paths it asked for (without their query values)
%%   ports    the closed ports it probed, in the order it first did
%%   agents   its web User-Agents
%%   kinds    its kinds of attack, counted
%%   gaps     the seconds between its attempts (their median: its rhythm)
%%   hours    the hours of the day (UTC) it was active
%%   net      its /24 (IPv4) or /48 (IPv6)
%%   payload  hosts its requests tell a victim to fetch from (wget/curl/tftp
%%            URLs, "http://..." in a path or a User-Agent): its own servers
%%
%% similarity/2 compares two fingerprints feature by feature (Jaccard for
%% sets, the order of first ports, rhythm and hours by closeness). It is a
%% match only when at least two independent features agree (match/2): one
%% public password list or one scanner's path list is shared by unrelated
%% botnets, so it never decides alone.
-module(detect_actor_fp).

-export([new/0, add/4, similarity/2, match/2, merge/2, payload_hosts/1, evidence/1, summary/1]).

-define(MAX_SET, 64).
-define(MAX_PORTS, 32).
-define(MAX_GAPS, 64).
-define(MATCH, 0.55).            %% the weighted score for one actor
-define(AGREE, 0.5).             %% a feature agrees at this similarity or more

-spec new() -> map().
new() ->
    #{creds => #{}, paths => #{}, ports => [], agents => #{}, kinds => #{}, gaps => [], hours => #{},
      net => undefined, payload => #{}, last => undefined, n => 0}.

%% One attempt: Kind (ssh | mail | web | weblogin | vpn | scan), its OCSF
%% event, the address it came from, into the fingerprint.
-spec add(atom(), map(), binary(), map()) -> map().
add(Kind, E, Ip, F0) ->
    T = time(E),
    F1 = F0#{n := maps:get(n, F0) + 1, kinds := bump(Kind, maps:get(kinds, F0)),
             net := case maps:get(net, F0) of undefined -> net(Ip); N -> N end,
             hours := bump(hour(T), maps:get(hours, F0)),
             gaps := case maps:get(last, F0) of
                         undefined -> maps:get(gaps, F0);
                         L when T >= L -> lists:sublist([(T - L) div 1000 | maps:get(gaps, F0)], ?MAX_GAPS);
                         _ -> maps:get(gaps, F0)
                     end,
             last := max_t(T, maps:get(last, F0))},
    F2 = case Kind of
        K when K =:= ssh; K =:= mail ->
            case get_in([<<"user">>, <<"name">>], E) of U when is_binary(U), U =/= <<>> -> put_set(creds, U, F1); _ -> F1 end;
        K when K =:= web; K =:= weblogin ->
            Path = get_in([<<"url">>, <<"path">>], E),
            UA = get_in([<<"http_request">>, <<"user_agent">>], E),
            F3 = case is_binary(Path) of true -> put_set(paths, strip_query(Path), F1); false -> F1 end,
            F4 = case is_binary(UA) andalso UA =/= <<>> of true -> put_set(agents, UA, F3); false -> F3 end,
            lists:foldl(fun(H, Acc) -> put_set(payload, H, Acc) end, F4,
                        payload_hosts(iolist_to_binary([bin(Path), <<" ">>, bin(UA)])));
        scan ->
            case get_in([<<"dst_endpoint">>, <<"port">>], E) of
                P when is_integer(P) ->
                    Ps = maps:get(ports, F1),
                    case lists:member(P, Ps) orelse length(Ps) >= ?MAX_PORTS of
                        true -> F1;
                        false -> F1#{ports := Ps ++ [P]}
                    end;
                _ -> F1
            end;
        _ -> F1
    end,
    F2.

%% -- comparing ------------------------------------------------------------------------------

%% #{score => 0..1, agree => [feature]}: the features both have, weighed.
-spec similarity(map(), map()) -> map().
similarity(A, B) ->
    Fs = [{creds, 0.30, jaccard(keys(creds, A), keys(creds, B))},
          {paths, 0.25, jaccard(keys(paths, A), keys(paths, B))},
          {ports, 0.15, ports(maps:get(ports, A), maps:get(ports, B))},
          {agents, 0.10, jaccard(keys(agents, A), keys(agents, B))},
          {payload, 0.30, jaccard(keys(payload, A), keys(payload, B))},
          {rhythm, 0.10, rhythm(maps:get(gaps, A), maps:get(gaps, B))},
          {hours, 0.05, hours(maps:get(hours, A), maps:get(hours, B))}],
    Known = [{K, W, S} || {K, W, S} <- Fs, S =/= undefined],
    case Known of
        [] -> #{score => 0.0, agree => []};
        _ ->
            Wt = lists:sum([W || {_, W, _} <- Known]),
            #{score => lists:sum([W * S || {_, W, S} <- Known]) / Wt,
              agree => [K || {K, _, S} <- Known, S >= ?AGREE]}
    end.

%% The same actor? Enough score, and two features agreeing (a shared payload
%% host counts double: a download server is not a public list).
-spec match(map(), map()) -> boolean().
match(A, B) ->
    #{score := S, agree := Ag} = similarity(A, B),
    Strength = length(Ag) + case lists:member(payload, Ag) of true -> 1; false -> 0 end,
    S >= ?MATCH andalso Strength >= 2.

%% An actor's fingerprint: the union of its addresses'.
-spec merge(map(), map()) -> map().
merge(A, B) ->
    #{creds => cap(maps:merge_with(fun(_, X, Y) -> X + Y end, maps:get(creds, A), maps:get(creds, B))),
      paths => cap(maps:merge_with(fun(_, X, Y) -> X + Y end, maps:get(paths, A), maps:get(paths, B))),
      ports => lists:sublist(maps:get(ports, A) ++ [P || P <- maps:get(ports, B), not lists:member(P, maps:get(ports, A))], ?MAX_PORTS),
      agents => cap(maps:merge_with(fun(_, X, Y) -> X + Y end, maps:get(agents, A), maps:get(agents, B))),
      kinds => maps:merge_with(fun(_, X, Y) -> X + Y end, maps:get(kinds, A), maps:get(kinds, B)),
      gaps => lists:sublist(maps:get(gaps, A) ++ maps:get(gaps, B), ?MAX_GAPS),
      hours => maps:merge_with(fun(_, X, Y) -> X + Y end, maps:get(hours, A), maps:get(hours, B)),
      net => maps:get(net, A),
      payload => maps:merge_with(fun(_, X, Y) -> X + Y end, maps:get(payload, A), maps:get(payload, B)),
      last => max_t(maps:get(last, A), maps:get(last, B)),
      n => maps:get(n, A) + maps:get(n, B)}.

%% Why two fingerprints are one actor, in words (for a finding).
-spec evidence(map()) -> [binary()].
evidence(#{agree := Ag}) ->
    [case K of
         creds -> <<"the same user names tried">>;
         paths -> <<"the same web paths asked for">>;
         ports -> <<"the same ports probed, in the same order">>;
         agents -> <<"the same User-Agent">>;
         payload -> <<"the same download server in its requests">>;
         rhythm -> <<"the same rhythm between attempts">>;
         hours -> <<"the same hours of the day">>
     end || K <- Ag].

%% A short description of a fingerprint.
-spec summary(map()) -> map().
summary(F) ->
    Top = fun(K, N) -> [X || {X, _} <- lists:sublist(lists:reverse(lists:keysort(2, maps:to_list(maps:get(K, F)))), N)] end,
    #{users => Top(creds, 8), paths => Top(paths, 8), ports => lists:sublist(maps:get(ports, F), 12),
      agents => Top(agents, 3), payload_hosts => Top(payload, 10), kinds => maps:get(kinds, F),
      rhythm_s => median(maps:get(gaps, F)), attempts => maps:get(n, F)}.

%% -- payloads ---------------------------------------------------------------------------------

%% Hosts a request tells a victim to download from: http(s)/ftp/tftp URLs,
%% wget/curl/tftp targets, anywhere in a path or User-Agent (raw or
%% %-encoded, "+" for spaces). Hosts as written: names or addresses.
-spec payload_hosts(binary()) -> [binary()].
payload_hosts(Text0) ->
    Text = string:lowercase(decode(Text0)),
    Urls = [H || [H] <- match_all(<<"(?:https?|ftp|tftp)://([a-z0-9.-]+|\\[[0-9a-f:]+\\])">>, Text)],
    Cmds = [H || [H] <- match_all(<<"(?:wget|curl|tftp|ftpget)\\s+(?:-[a-z]+\\s+)*([0-9]{1,3}(?:\\.[0-9]{1,3}){3})">>, Text)],
    lists:usort([H || H <- Urls ++ Cmds, H =/= <<"localhost">>, H =/= <<"127.0.0.1">>, byte_size(H) > 3,
                      binary:match(H, <<".">>) =/= nomatch orelse binary:match(H, <<":">>) =/= nomatch]).

decode(B) ->
    D = binary:replace(B, <<"+">>, <<" ">>, [global]),
    try uri_string:percent_decode(D) of
        R when is_binary(R) -> R;
        _ -> D
    catch _:_ -> D
    end.

match_all(Re, T) ->
    case re:run(T, Re, [global, {capture, all_but_first, binary}]) of
        {match, L} -> L;
        nomatch -> []
    end.

%% -- helpers -----------------------------------------------------------------------------------

put_set(K, V, F) ->
    M = maps:get(K, F),
    case maps:is_key(V, M) orelse map_size(M) < ?MAX_SET of
        true -> F#{K := maps:update_with(V, fun(N) -> N + 1 end, 1, M)};
        false -> F
    end.

cap(M) when map_size(M) =< ?MAX_SET -> M;
cap(M) -> maps:from_list(lists:sublist(lists:reverse(lists:keysort(2, maps:to_list(M))), ?MAX_SET)).

keys(K, F) -> maps:keys(maps:get(K, F)).

jaccard([], _) -> undefined;
jaccard(_, []) -> undefined;
jaccard(A, B) ->
    SA = sets:from_list(A, [{version, 2}]), SB = sets:from_list(B, [{version, 2}]),
    sets:size(sets:intersection(SA, SB)) / sets:size(sets:union(SA, SB)).

%% the same first ports in the same order: the longest common prefix of the
%% sequences, against the shorter one; at least 3 ports each
ports(A, B) when length(A) < 3; length(B) < 3 -> undefined;
ports(A, B) ->
    P = length(lists:takewhile(fun({X, Y}) -> X =:= Y end, lists:zip(lists:sublist(A, length(B)), lists:sublist(B, length(A))))),
    max(P / min(length(A), length(B)), jaccard(A, B)).

%% the median gaps within a factor of 1.5 of each other: 1; within 3: 0.5
rhythm(A, B) when length(A) < 5; length(B) < 5 -> undefined;
rhythm(A, B) ->
    MA = max(1, median(A)), MB = max(1, median(B)),
    R = max(MA, MB) / min(MA, MB),
    if R =< 1.5 -> 1.0; R =< 3 -> 0.5; true -> 0.0 end.

%% the overlap of the active hours' histograms
hours(A, B) when map_size(A) < 1; map_size(B) < 1 -> undefined;
hours(A, B) ->
    TA = lists:sum(maps:values(A)), TB = lists:sum(maps:values(B)),
    lists:sum([min(maps:get(H, A, 0) / TA, maps:get(H, B, 0) / TB) || H <- lists:seq(0, 23)]).

median([]) -> 0;
median(L) -> lists:nth((length(L) + 1) div 2, lists:sort(L)).

bump(K, M) -> maps:update_with(K, fun(N) -> N + 1 end, 1, M).

hour(T) -> {_, {H, _, _}} = calendar:system_time_to_universal_time(T, millisecond), H.

max_t(undefined, T) -> T;
max_t(T, undefined) -> T;
max_t(A, B) -> max(A, B).

time(E) ->
    case maps:get(<<"time">>, E, undefined) of
        T when is_integer(T) -> T;
        _ -> erlang:system_time(millisecond)
    end.

strip_query(P) -> hd(binary:split(P, <<"?">>)).

net(Ip) ->
    case inet:parse_address(binary_to_list(Ip)) of
        {ok, {A, B, C, _}} -> iolist_to_binary(io_lib:format("~b.~b.~b.0/24", [A, B, C]));
        {ok, {A, B, C, _, _, _, _, _}} -> iolist_to_binary(io_lib:format("~.16b:~.16b:~.16b::/48", [A, B, C]));
        _ -> undefined
    end.

bin(B) when is_binary(B) -> B;
bin(_) -> <<>>.

get_in([], V) -> V;
get_in([K | Ks], M) when is_map(M) -> get_in(Ks, maps:get(K, M, null));
get_in(_, _) -> null.
