%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_proxies.erl — the proxies in front of this host's services
%% (Cloudflare, a load balancer): their addresses carry many visitors, so a
%% finding about one never asks to block it. The detect app env proxies
%% (a list of addresses and ranges) and the file proxies_file
%% (/etc/antodon/proxies.list: one a line, # comments; read at each check,
%% so an edit takes effect at once; a missing file is none).
%%
%%   true = detect_proxies:is_proxy(<<"162.158.60.132">>)
-module(detect_proxies).

-export([is_proxy/1, overlaps/1, ranges/0, in_range/2]).

-spec is_proxy(binary()) -> boolean().
is_proxy(Ip) ->
    case inet:parse_strict_address(binary_to_list(Ip)) of
        {ok, A} -> lists:any(fun(R) -> in_range(A, R) end, ranges());
        _ -> false
    end.

%% Does the range ("162.158.1.0/24") overlap a proxy's (either inside the other)?
-spec overlaps(binary()) -> boolean().
overlaps(Range) ->
    case range(Range) of
        {true, {Net, Len} = R} -> lists:any(fun({PNet, PLen} = P) -> in_range(Net, P) orelse (PLen >= Len andalso in_range(PNet, R)) end,
                                            ranges());
        false -> false
    end.

%% [{Address, PrefixLength}]
-spec ranges() -> [{inet:ip_address(), non_neg_integer()}].
ranges() ->
    File = case application:get_env(detect, proxies_file, "/etc/antodon/proxies.list") of
        F when is_list(F); is_binary(F) ->
            case file:read_file(F) of
                {ok, B} -> [string:trim(hd(binary:split(L, <<"#">>))) || L <- binary:split(B, <<"\n">>, [global])];
                {error, _} -> []
            end;
        _ -> []
    end,
    lists:filtermap(fun range/1, [E || E <- application:get_env(detect, proxies, []) ++ File, E =/= <<>>, E =/= ""]).

range(E) ->
    S = unicode:characters_to_list(E),
    {AddrS, Len} = case string:split(S, "/") of
        [A, L] -> {A, catch list_to_integer(L)};
        [A] -> {A, full}
    end,
    case inet:parse_strict_address(AddrS) of
        {ok, Addr} ->
            Max = case tuple_size(Addr) of 4 -> 32; 8 -> 128 end,
            case Len of
                full -> {true, {Addr, Max}};
                N when is_integer(N), N >= 0, N =< Max -> {true, {Addr, N}};
                _ -> false
            end;
        _ -> false
    end.

-spec in_range(inet:ip_address(), {inet:ip_address(), non_neg_integer()}) -> boolean().
in_range(A, {Net, Len}) when tuple_size(A) =:= tuple_size(Net) ->
    Bits = tuple_size(A) * case tuple_size(A) of 4 -> 8; 8 -> 16 end,
    int(A) bsr (Bits - Len) =:= int(Net) bsr (Bits - Len);
in_range(_, _) -> false.

int({A, B, C, D}) -> (A bsl 24) bor (B bsl 16) bor (C bsl 8) bor D;
int(T) -> lists:foldl(fun(W, Acc) -> (Acc bsl 16) bor W end, 0, tuple_to_list(T)).
