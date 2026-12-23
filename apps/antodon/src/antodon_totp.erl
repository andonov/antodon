%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_totp.erl — time-based one-time passwords (RFC 6238 over RFC
%% 4226: HMAC-SHA1, 30 s steps, 6 digits), as authenticator apps make
%% them, and the base32 (RFC 4648) their secrets are typed or scanned in.
-module(antodon_totp).

-export([new_secret/0, code/2, step/1, check/4, base32/1, unbase32/1, uri/3]).

-define(STEP_S, 30).
-define(DIGITS, 6).

%% 160 random bits, the size RFC 4226 recommends.
-spec new_secret() -> binary().
new_secret() -> crypto:strong_rand_bytes(20).

-spec step(integer()) -> non_neg_integer().
step(UnixS) -> UnixS div ?STEP_S.

%% The code for a time step.
-spec code(binary(), non_neg_integer()) -> binary().
code(Secret, Step) ->
    Mac = crypto:mac(hmac, sha, Secret, <<Step:64>>),
    Offset = binary:last(Mac) band 16#0f,
    <<_:Offset/binary, P:32, _/binary>> = Mac,
    N = (P band 16#7fffffff) rem 1000000,
    iolist_to_binary(io_lib:format("~6..0b", [N])).

%% Does Code fit the time UnixS (one step either side for clock drift),
%% for a step later than LastStep (a code is good once)? {ok, Step}.
-spec check(binary(), binary(), integer(), integer()) -> {ok, non_neg_integer()} | error.
check(Secret, Code, UnixS, LastStep) when is_binary(Code), byte_size(Code) =:= ?DIGITS ->
    Now = step(UnixS),
    Fits = [S || S <- [Now - 1, Now, Now + 1], S > LastStep, crypto:hash_equals(code(Secret, S), Code)],
    case Fits of
        [S | _] -> {ok, S};
        [] -> error
    end;
check(_, _, _, _) -> error.

%% otpauth://totp/Antodon:<account>?secret=...&issuer=Antodon: what the
%% QR code or the app's "enter a key" takes.
-spec uri(binary(), binary(), binary()) -> binary().
uri(Secret, Account, Issuer) ->
    Label = uri_string:quote(<<Issuer/binary, ":", Account/binary>>),
    iolist_to_binary(["otpauth://totp/", Label, "?secret=", base32(Secret), "&issuer=", uri_string:quote(Issuer),
                      "&algorithm=SHA1&digits=6&period=30"]).

%% -- base32 (RFC 4648, no padding) ------------------------------------------------

-define(ALPHA, <<"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567">>).

-spec base32(binary()) -> binary().
base32(Bin) -> << <<(binary:at(?ALPHA, X))>> || <<X:5>> <= pad5(Bin) >>.

pad5(Bin) ->
    Bits = bit_size(Bin),
    case Bits rem 5 of 0 -> Bin; R -> <<Bin/bitstring, 0:(5 - R)>> end.

%% Spaces, dashes, lower case and padding as people type them are fine.
-spec unbase32(binary()) -> {ok, binary()} | error.
unbase32(Text) ->
    Clean = << <<C>> || <<C>> <= string:uppercase(Text), C =/= $\s, C =/= $-, C =/= $= >>,
    try
        Bits = << <<(value(C)):5>> || <<C>> <= Clean >>,
        Whole = bit_size(Bits) div 8 * 8,
        <<Out:Whole/bitstring, _/bitstring>> = Bits,
        {ok, Out}
    catch _:_ -> error
    end.

value(C) when C >= $A, C =< $Z -> C - $A;
value(C) when C >= $2, C =< $7 -> C - $2 + 26.
