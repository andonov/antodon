%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% respond_actions.erl — the actions Antodon can take (spec §13, FR-RE-02,
%% FR-RE-04). R0 has the firewall pair; the rest of the v1 set arrives with
%% the helper's T2 actions in R1. Every action names its tier, its
%% rollback and a default time box; anything not listed here is guidance,
%% never automatic.
-module(respond_actions).

-export([names/0, get/1, validate/2, describe/2]).
-compile({no_auto_import, [get/1]}).

-define(DAY_S, 86_400).
-define(MAX_TTL_S, 30 * ?DAY_S).

-spec names() -> [binary()].
names() -> [<<"block_ip">>, <<"unblock_ip">>].

%% tier: t1 reversible, low impact. rollback: the action that undoes it.
-spec get(binary()) -> {ok, map()} | {error, binary()}.
get(<<"block_ip">>) ->
    {ok, #{name => <<"block_ip">>, tier => t1, rollback => <<"unblock_ip">>, default_ttl_s => ?DAY_S}};
get(<<"unblock_ip">>) ->
    {ok, #{name => <<"unblock_ip">>, tier => t1, rollback => <<"block_ip">>, default_ttl_s => null}};
get(Name) ->
    {error, <<"not an action Antodon can take: ", (to_bin(Name))/binary,
              " (the actions are ", (iolist_to_binary(lists:join(<<", ">>, names())))/binary, ")">>}.

%% Checked, normalised parameters (the helper's own checks still apply).
-spec validate(binary(), map()) -> {ok, map()} | {error, binary()}.
validate(Name, Params) when is_map(Params) ->
    try
        Ip = ip(maps:get(<<"ip">>, Params, undefined)),
        case Name of
            <<"block_ip">> ->
                Dir = direction(maps:get(<<"direction">>, Params, <<"in">>)),
                binary:match(Ip, <<"/">>) =/= nomatch andalso Dir =/= <<"in">> andalso
                    throw(<<"a range is blocked inbound only (direction in)">>),
                Ttl = case maps:get(<<"ttl_s">>, Params, ?DAY_S) of
                    T when is_integer(T), T >= 60, T =< ?MAX_TTL_S -> T;
                    _ -> throw(<<"ttl_s must be 60 to ", (integer_to_binary(?MAX_TTL_S))/binary, " seconds">>)
                end,
                Reason = case maps:get(<<"reason">>, Params, <<>>) of
                    R when is_binary(R) -> binary:part(R, 0, min(byte_size(R), 200));
                    _ -> <<>>
                end,
                {ok, #{<<"ip">> => Ip, <<"direction">> => Dir, <<"ttl_s">> => Ttl, <<"reason">> => Reason}};
            <<"unblock_ip">> ->
                {ok, #{<<"ip">> => Ip, <<"direction">> => direction(maps:get(<<"direction">>, Params, <<"both">>))}};
            _ ->
                {error, element(2, get(Name))}
        end
    catch throw:Why -> {error, Why}
    end;
validate(_, _) -> {error, <<"parameters must be an object">>}.

%% What the owner sees before deciding (FR-RE-04): target, effect, rollback.
-spec describe(binary(), map()) -> #{target := binary(), effect := binary(), rollback := binary()}.
describe(<<"block_ip">>, #{<<"ip">> := Ip, <<"direction">> := Dir, <<"ttl_s">> := Ttl}) ->
    #{target => Ip,
      effect => iolist_to_binary(["Drop ", case Dir of <<"in">> -> "traffic from "; <<"out">> -> "traffic to ";
                                                     <<"both">> -> "all traffic to and from " end,
                                  Ip, " in Antodon's own firewall table for ", duration(Ttl)]),
      rollback => iolist_to_binary(["The block ends by itself after ", duration(Ttl),
                                    "; unblock_ip ", Ip, " ends it at once"])};
describe(<<"unblock_ip">>, #{<<"ip">> := Ip}) ->
    #{target => Ip, effect => <<"Remove Antodon's block of ", Ip/binary>>,
      rollback => <<"block_ip ", Ip/binary, " blocks it again">>}.

%% -- Internal -----------------------------------------------------------------

%% An address, or a range of a network attacking together: a /24 (IPv4) or a
%% /48 (IPv6) at most, as its network ("198.19.203.17/24" -> "198.19.203.0/24")
ip(V) when is_binary(V) ->
    case binary:split(V, <<"/">>) of
        [A0, L0] ->
            case {inet:parse_strict_address(binary_to_list(A0)), catch binary_to_integer(L0)} of
                {{ok, A}, L} when is_integer(L) ->
                    {Min, Max, Bits} = case tuple_size(A) of 4 -> {24, 32, 32}; 8 -> {48, 128, 128} end,
                    (L >= Min andalso L =< Max) orelse
                        throw(<<"a range is a /", (integer_to_binary(Min))/binary, " to /", (integer_to_binary(Max))/binary, ": ", V/binary>>),
                    Net = network(A, L, Bits),
                    case L of Max -> list_to_binary(inet:ntoa(Net)); _ -> iolist_to_binary([inet:ntoa(Net), $/, integer_to_binary(L)]) end;
                _ -> throw(<<"not an IP address or range: ", V/binary>>)
            end;
        [_] ->
            case inet:parse_strict_address(binary_to_list(V)) of
                {ok, A} -> list_to_binary(inet:ntoa(A));
                {error, _} -> throw(<<"not an IP address: ", V/binary>>)
            end
    end;
ip(_) -> throw(<<"ip is missing">>).

network(A, L, Bits) ->
    W = case Bits of 32 -> 8; 128 -> 16 end,
    Int = lists:foldl(fun(X, Acc) -> (Acc bsl W) bor X end, 0, tuple_to_list(A)),
    Masked = (Int bsr (Bits - L)) bsl (Bits - L),
    N = Bits div W,
    list_to_tuple([(Masked bsr (W * (N - 1 - I))) band ((1 bsl W) - 1) || I <- lists:seq(0, N - 1)]).

direction(D) when D =:= <<"in">>; D =:= <<"out">>; D =:= <<"both">> -> D;
direction(D) -> throw(<<"direction must be in, out or both, not ", (to_bin(D))/binary>>).

duration(S) when S rem ?DAY_S =:= 0 -> plural(S div ?DAY_S, "day");
duration(S) when S rem 3600 =:= 0 -> plural(S div 3600, "hour");
duration(S) when S rem 60 =:= 0 -> plural(S div 60, "minute");
duration(S) -> plural(S, "second").

plural(1, Unit) -> ["1 ", Unit];
plural(N, Unit) -> [integer_to_list(N), " ", Unit, "s"].

to_bin(B) when is_binary(B) -> B;
to_bin(T) -> iolist_to_binary(io_lib:format("~0p", [T])).
