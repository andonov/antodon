%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% evstore_bloom.erl — Bloom filters for the block index: "might this block
%% contain term T?" without reading the block. No false negatives; false
%% positives about 1 % at the size build/1 picks.
%%
%% A filter is {bloom, M, K, Bits}: M bits (Bits, a binary of M rounded up
%% to whole bytes), K hash functions by double hashing of two phash2 values.
%% Built once per sealed block from its distinct terms, never changed.
-module(evstore_bloom).

-export([build/1, member/2, size_bytes/1]).

-define(BITS_PER_TERM, 10).   %% ~1 % false positives with K = 7
-define(K, 7).
-define(MIN_BITS, 64).

-type bloom() :: {bloom, pos_integer(), pos_integer(), binary()}.
-export_type([bloom/0]).

%% A filter holding every term (any Erlang terms; duplicates are fine).
-spec build([term()]) -> bloom().
build(Terms) ->
    Distinct = lists:usort(Terms),
    M = max(?MIN_BITS, length(Distinct) * ?BITS_PER_TERM),
    Positions = lists:usort([P || T <- Distinct, P <- positions(T, M, ?K)]),
    {bloom, M, ?K, bitset(Positions, (M + 7) div 8)}.

-spec member(term(), bloom()) -> boolean().
member(T, {bloom, M, K, Bits}) ->
    lists:all(fun(P) -> bit(Bits, P) end, positions(T, M, K)).

-spec size_bytes(bloom()) -> non_neg_integer().
size_bytes({bloom, _, _, Bits}) -> byte_size(Bits).

%% -- Internal -----------------------------------------------------------------

positions(T, M, K) ->
    H1 = erlang:phash2(T, 1 bsl 32),
    H2 = erlang:phash2({T, 16#9e3779b9}, 1 bsl 32) bor 1,   %% odd: cycles through all M
    [(H1 + I * H2) rem M || I <- lists:seq(0, K - 1)].

bit(Bits, P) ->
    Byte = P div 8,
    <<_:Byte/binary, B, _/binary>> = Bits,
    B band (1 bsl (P rem 8)) =/= 0.

%% A binary of Bytes bytes with the given (sorted, distinct) bit positions set.
bitset(Positions, Bytes) ->
    {Acc, Next} = lists:foldl(
        fun(P, {Acc, Cur}) ->
            Byte = P div 8,
            Mask = 1 bsl (P rem 8),
            case Cur of
                {Byte, V} -> {Acc, {Byte, V bor Mask}};
                {Prev, V} -> {[{Prev, V} | Acc], {Byte, Mask}};
                none      -> {Acc, {Byte, Mask}}
            end
        end, {[], none}, Positions),
    Set = lists:reverse(case Next of none -> Acc; _ -> [Next | Acc] end),
    iolist_to_binary(fill(Set, 0, Bytes)).

fill([], At, Bytes) -> [<<0:((Bytes - At) * 8)>>];
fill([{Byte, V} | Rest], At, Bytes) -> [<<0:((Byte - At) * 8)>>, V | fill(Rest, Byte + 1, Bytes)].
