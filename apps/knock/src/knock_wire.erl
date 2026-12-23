%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% knock_wire.erl — a knock, the one UDP packet a peer sends (110 bytes),
%% and the peers file. Pure: no keys read, no sockets.
%%
%%   "AKN1" | to (8) | from (8) | time_ms (8) | nonce (16) | ttl_s (2) | signature (64)
%%
%%   to, from    the first 8 bytes of SHA-256 of the receiver's and the
%%               sender's Ed25519 public keys: a knock for one host is
%%               refused by every other
%%   time_ms     the sender's clock; refused beyond ±30 s of the receiver's
%%   nonce       random; a knock seen once is refused again (replay)
%%   signature   Ed25519, by the sender, of "antodon-knock-v1" and the 46
%%               bytes before it
%%
%% The address SSH opens for is the packet's source address, never a field
%% of the knock: a knock captured on the way cannot open SSH for anyone else.
%%
%% The peers file (/etc/antodon/knock-peers), one peer a line, # comments:
%%
%%   name  public-key  [host[:port]]  [from=CIDR,...]  [ttl=SECONDS]
%%
%%   public-key  base64 of the 32-byte Ed25519 key (antodon knock key)
%%   host:port   where to knock to open SSH there (needed to knock it)
%%   from        the addresses its knocks may come from (default: any)
%%   ttl         how long its knock opens SSH here, at most (default 300)
-module(knock_wire).

-export([encode/5, verify/6, fingerprint/1, parse_peers/1, peer_line/1, window_ms/0]).

-define(MAGIC, "AKN1").
-define(CONTEXT, <<"antodon-knock-v1">>).
-define(WINDOW_MS, 30_000).
-define(SIZE, 110).

window_ms() -> ?WINDOW_MS.

-spec fingerprint(binary()) -> binary().
fingerprint(Pub) -> binary:part(crypto:hash(sha256, Pub), 0, 8).

%% A knock from MyPriv/MyPub to the peer whose key is ToPub.
-spec encode(binary(), binary(), binary(), integer(), 1..65535) -> binary().
encode(MyPriv, MyPub, ToPub, NowMs, Ttl) ->
    Body = <<?MAGIC, (fingerprint(ToPub))/binary, (fingerprint(MyPub))/binary, NowMs:64, (crypto:strong_rand_bytes(16))/binary,
             Ttl:16>>,
    Sig = crypto:sign(eddsa, none, <<?CONTEXT/binary, Body/binary>>, [MyPriv, ed25519]),
    <<Body/binary, Sig/binary>>.

%% Is Bin a good knock for me (MyPub) from Src, now (NowMs)? Peers: the
%% parsed peers file. Seen: fun(FromFp, Nonce) -> boolean(), true when this
%% nonce came already (the caller remembers it otherwise).
%% {ok, Peer, TtlS} | {error, Why}
-spec verify(binary(), inet:ip_address(), integer(), binary(), [map()], fun((binary(), binary()) -> boolean())) ->
    {ok, map(), pos_integer()} | {error, binary()}.
verify(<<?MAGIC, To:8/binary, From:8/binary, T:64, Nonce:16/binary, Ttl:16, Sig:64/binary>> = Bin, Src, NowMs, MyPub,
        Peers, Seen) when byte_size(Bin) =:= ?SIZE ->
    Body = binary:part(Bin, 0, ?SIZE - 64),
    case {To =:= fingerprint(MyPub), [P || #{fp := Fp} = P <- Peers, Fp =:= From]} of
        {false, _} -> {error, <<"not for this host">>};
        {true, []} -> {error, <<"from no known peer">>};
        {true, [#{key := Key, name := Name} = P | _]} ->
            Ok = try crypto:verify(eddsa, none, <<?CONTEXT/binary, Body/binary>>, Sig, [Key, ed25519])
                 catch _:_ -> false end,
            if
                not Ok -> {error, <<"bad signature (", Name/binary, ")">>};
                abs(NowMs - T) > ?WINDOW_MS -> {error, <<"too old or from the future (", Name/binary, ": clocks differ?)">>};
                Ttl =:= 0 -> {error, <<"asks for no time">>};
                true ->
                    case allowed_from(Src, maps:get(from, P, [])) of
                        false -> {error, <<"from an address ", Name/binary, " may not knock from">>};
                        true ->
                            %% the nonce last: only a knock good in every other way is remembered
                            case Seen(From, Nonce) of
                                true -> {error, <<"replayed (", Name/binary, ")">>};
                                false -> {ok, P, min(Ttl, maps:get(ttl, P, 300))}
                            end
                    end
            end
    end;
verify(_, _, _, _, _, _) -> {error, <<"not a knock">>}.

allowed_from(_Src, []) -> true;
allowed_from(Src, Cidrs) ->
    Ip = list_to_binary(inet:ntoa(Src)),
    lists:any(fun(C) -> netaudit_ipt:in_cidr(Ip, C) =:= true end, Cidrs).

%% -- the peers file ---------------------------------------------------------------

%% [#{name, key, fp, host, port, from, ttl}] and the lines refused.
-spec parse_peers(binary()) -> {[map()], [{pos_integer(), binary()}]}.
parse_peers(Text) ->
    Lines = lists:enumerate(binary:split(Text, <<"\n">>, [global])),
    Parsed = [{N, peer(string:split(string:trim(hd(binary:split(L, <<"#">>))), " ", all))} || {N, L} <- Lines],
    {[P || {_, {ok, P}} <- Parsed], [{N, Why} || {N, {error, Why}} <- Parsed]}.

peer([<<>>]) -> skip;
peer(Fields0) ->
    case [F || F <- Fields0, F =/= <<>>] of
        [Name, Key64 | Rest] ->
            case {valid_name(Name), catch base64:decode(Key64)} of
                {false, _} -> {error, <<"a name is letters, digits, - and _: ", Name/binary>>};
                {true, Key} when is_binary(Key), byte_size(Key) =:= 32 ->
                    opts(Rest, #{name => Name, key => Key, fp => fingerprint(Key), host => null, port => null, from => [],
                                 ttl => 300});
                _ -> {error, <<"not a public key (base64 of 32 bytes): ", Key64/binary>>}
            end;
        _ -> {error, <<"a line is: name public-key [host[:port]] [from=CIDR,...] [ttl=S]">>}
    end.

opts([], P) -> {ok, P};
opts([<<"from=", Cs/binary>> | Rest], P) ->
    Cidrs = binary:split(Cs, <<",">>, [global, trim_all]),
    case [C || C <- Cidrs, netaudit_ipt:in_cidr(hd(binary:split(C, <<"/">>)), C) =/= true] of
        [] -> opts(Rest, P#{from := Cidrs});
        [Bad | _] -> {error, <<"from: not an address or range: ", Bad/binary>>}
    end;
opts([<<"ttl=", T/binary>> | Rest], P) ->
    case catch binary_to_integer(T) of
        N when is_integer(N), N >= 10, N =< 3600 -> opts(Rest, P#{ttl := N});
        _ -> {error, <<"ttl: 10 to 3600 seconds">>}
    end;
opts([HostPort | Rest], #{host := null} = P) ->
    case host_port(HostPort) of
        {ok, H, Port} -> opts(Rest, P#{host := H, port := Port});
        error -> {error, <<"not host[:port]: ", HostPort/binary>>}
    end;
opts([X | _], _) -> {error, <<"unexpected: ", X/binary>>}.

%% "lab-b.example", "203.0.113.5:62201", "[2001:db8::5]:62201", "2001:db8::5"
host_port(<<"[", R/binary>>) ->
    case binary:split(R, <<"]">>) of
        [H, <<>>] -> {ok, H, null};
        [H, <<":", P/binary>>] -> port(H, P);
        _ -> error
    end;
host_port(B) ->
    case binary:split(B, <<":">>, [global]) of
        [H] -> {ok, H, null};
        [H, P] -> port(H, P);
        _ -> {ok, B, null}            %% a bare IPv6 address
    end.

port(H, P) ->
    case catch binary_to_integer(P) of
        N when is_integer(N), N > 0, N < 65536, H =/= <<>> -> {ok, H, N};
        _ -> error
    end.

valid_name(N) -> byte_size(N) > 0 andalso byte_size(N) =< 64 andalso
                 lists:all(fun(C) -> (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse
                                     (C >= $0 andalso C =< $9) orelse C =:= $- orelse C =:= $_ orelse C =:= $. end,
                           binary_to_list(N)).

%% This host's line for a peer's file: name, key (and the peer adds host:port).
peer_line(#{name := Name, key := Pub}) -> <<Name/binary, " ", (base64:encode(Pub))/binary>>.
