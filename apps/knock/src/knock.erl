%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% knock.erl — port knocking between Antodon hosts (knock_wire.erl: the
%% packet and the peers file; the helper's knock.rs: the receiving end).
%%
%% Opening SSH on a peer:   knock:send(PeerName) — one signed UDP packet to
%%                          the peer's host:port; its node checks it and its
%%                          helper lets this host's address reach SSH for a
%%                          few minutes. No answer comes (the port stays
%%                          closed): antodon knock tries SSH after it.
%% A peer opening SSH here: a reader takes the knocks the helper received
%%                          (knock_take), checks each (a listed peer's
%%                          signature, for this host, fresh, never seen) and
%%                          asks the helper to let its source reach SSH
%%                          (allow_ssh). Each opening and each refusal goes
%%                          to the audit log.
%%
%% This host's key: an Ed25519 key pair made at first start, key_file
%% (default ANTODON_DATA_DIR/knock/ed25519.key): mode 0600 where allowed.
%% In the node's unit file:change_mode fails (it also calls chown, which
%% the system call filter refuses): the file keeps the unit's umask (0640,
%% _antodon's, in a 0750 directory). Its public
%% half is what a peer lists (status/0, antodon knock key).
%%
%% Knocking never stops the node: without a key (the file unreadable, the
%% directory not writable) it is off, and status/0 says why.
-module(knock).
-behaviour(gen_server).

-export([start_link/0, send/1, status/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-export([load_key/1, received/3]).     %% for tests

-define(RECENT, 50).
-define(OFF_RETRY_MS, 30_000).         %% knocking off in the helper: ask again (it may be turned on)
-define(ERROR_RETRY_MS, 10_000).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Knock on a peer: {ok, #{peer, host, port}} | {error, Why}.
-spec send(binary()) -> {ok, map()} | {error, binary()}.
send(Peer) -> gen_server:call(?MODULE, {send, Peer}, 15_000).

-spec status() -> map().
status() -> gen_server:call(?MODULE, status).

%% -- gen_server -------------------------------------------------------------------

init([]) ->
    S = #{recent => [], seen => #{}, listening => unknown},
    try load_key(key_file()) of
        {Priv, Pub} ->
            Self = self(),
            Reader = spawn_link(fun() -> reader(Self) end),
            {ok, S#{priv => Priv, pub => Pub, reader => Reader}}
    catch C:E ->
        Why = reason({C, E}),
        logger:error("[knock] no key (~s): port knocking is off: ~s", [key_file(), Why]),
        {ok, S#{off => Why}}
    end.

handle_call(status, _From, #{off := Why} = S) ->
    {reply, #{off => Why, key_file => list_to_binary(key_file()), listening => false, peers => [], peers_refused => [],
              recent => [], line => null}, S};
handle_call({send, _}, _From, #{off := Why} = S) -> {reply, {error, <<"port knocking is off: ", Why/binary>>}, S};
handle_call({send, Name}, _From, S) -> {reply, do_send(Name, S), S};
handle_call(status, _From, #{pub := Pub, recent := R, listening := L} = S) ->
    {Peers, Bad} = peers(),
    {reply, #{public_key => base64:encode(Pub), fingerprint => binary:encode_hex(knock_wire:fingerprint(Pub), lowercase),
              line => knock_wire:peer_line(#{name => host_name(), key => Pub}),
              listening => L, peers_file => list_to_binary(peers_file()),
              peers => [maps:with([name, host, port, from, ttl], P#{fingerprint => binary:encode_hex(Fp, lowercase)})
                        || #{fp := Fp} = P <- Peers],
              peers_refused => [#{line => N, why => W} || {N, W} <- Bad],
              recent => R}, S};
%% the reader's knocks: checked here, where the key and the nonces are
handle_call({knocks, Ks}, _From, S) ->
    {reply, ok, lists:foldl(fun(K, Acc) ->
                                try received(K, erlang:system_time(millisecond), Acc)
                                catch C:E -> logger:error("[knock] a knock: ~0p:~0p", [C, E]), Acc
                                end
                            end, S, Ks)};
handle_call({listening, L}, _From, S) -> {reply, ok, S#{listening := L}}.

handle_cast(_Msg, S) -> {noreply, S}.
handle_info(_Msg, S) -> {noreply, S}.
terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% -- receiving --------------------------------------------------------------------

%% Long-polls the helper (a connection of its own: blocks never wait behind it).
reader(Owner) ->
    try reader1(Owner)
    catch C:E:St ->
        %% never a crash loop (it would take the supervisor, and the node, down)
        logger:error("[knock] reading knocks: ~0p:~0p ~0p", [C, E, St]),
        timer:sleep(?ERROR_RETRY_MS)
    end,
    reader(Owner).

reader1(Owner) ->
    case respond_helper:call_once(<<"knock_take">>, #{wait_ms => 20_000}, 30_000) of
        {ok, #{<<"knocks">> := Ks}} ->
            gen_server:call(Owner, {listening, true}),
            _ = Ks =/= [] andalso gen_server:call(Owner, {knocks, Ks}, 60_000),
            ok;
        {error, {<<"not_configured">>, _}} ->
            gen_server:call(Owner, {listening, false}),
            timer:sleep(?OFF_RETRY_MS);
        Other ->
            logger:notice("[knock] the helper's knocks cannot be read: ~0p", [Other]),
            gen_server:call(Owner, {listening, unknown}),
            timer:sleep(?ERROR_RETRY_MS)
    end.

%% One knock from the helper: #{<<"src">>, <<"data">> (hex), <<"at">>}.
received(#{<<"src">> := SrcB, <<"data">> := Hex}, NowMs, #{pub := Pub, seen := Seen0} = S) ->
    Seen = maps:filter(fun(_, Until) -> Until > NowMs end, Seen0),
    {ok, Src} = inet:parse_address(binary_to_list(SrcB)),
    Bin = try binary:decode_hex(Hex) catch _:_ -> <<>> end,
    {Peers, _} = peers(),
    Result = knock_wire:verify(Bin, Src, NowMs, Pub, Peers, fun(From, Nonce) -> maps:is_key({From, Nonce}, Seen) end),
    %% a good knock's nonce is remembered for twice the clock window
    Seen1 = case {Result, Bin} of
        {{ok, _, _}, <<_:12/binary, From:8/binary, _:8/binary, Nonce:16/binary, _/binary>>} ->
            Seen#{{From, Nonce} => NowMs + 2 * knock_wire:window_ms()};
        _ -> Seen
    end,
    Event = case Result of
        {ok, #{name := Name}, Ttl} ->
            case respond_helper:call(<<"allow_ssh">>, #{ip => SrcB, ttl_s => Ttl, peer => Name}) of
                {ok, _} ->
                    logger:notice("[knock] ~s (~s) knocked: SSH open to it for ~b s", [Name, SrcB, Ttl]),
                    audit(<<"knock.ssh_opened">>, SrcB, #{peer => Name, ttl_s => Ttl}),
                    #{result => opened, peer => Name, ttl_s => Ttl};
                {error, Why} ->
                    logger:warning("[knock] ~s (~s) knocked, but the helper refused: ~0p", [Name, SrcB, Why]),
                    audit(<<"knock.refused">>, SrcB, #{peer => Name, why => reason(Why)}),
                    #{result => refused, peer => Name, why => reason(Why)}
            end;
        {error, Why} ->
            logger:notice("[knock] a knock from ~s refused: ~s", [SrcB, Why]),
            audit(<<"knock.refused">>, SrcB, #{why => Why}),
            #{result => refused, why => Why}
    end,
    S#{seen := Seen1, recent := lists:sublist([Event#{at => NowMs, src => SrcB} | maps:get(recent, S)], ?RECENT)};
received(_, _, S) -> S.

audit(Action, Src, Data) -> _ = audit_log:append(<<"knock">>, Action, Src, Data), ok.

reason({C, M}) when is_binary(C), is_binary(M) -> <<C/binary, ": ", M/binary>>;
reason({error, E}) -> reason(E);
reason(B) when is_binary(B) -> B;
reason(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

%% -- sending ----------------------------------------------------------------------

do_send(Name, #{priv := Priv, pub := Pub}) ->
    {Peers, _} = peers(),
    case [P || #{name := N} = P <- Peers, N =:= Name] of
        [] -> {error, <<"no peer named ", Name/binary, " in ", (list_to_binary(peers_file()))/binary>>};
        [#{host := null}] -> {error, <<Name/binary, " has no host in the peers file: it can knock here, not be knocked">>};
        [#{host := Host, port := Port0, key := ToPub}] ->
            Port = case Port0 of null -> application:get_env(knock, default_port, 62201); _ -> Port0 end,
            Ttl = application:get_env(knock, ttl_s, 120),
            Packet = knock_wire:encode(Priv, Pub, ToPub, erlang:system_time(millisecond), Ttl),
            case resolve(Host) of
                {ok, Addr} ->
                    Family = case tuple_size(Addr) of 4 -> inet; 8 -> inet6 end,
                    {ok, Sock} = gen_udp:open(0, [binary, Family]),
                    R = gen_udp:send(Sock, Addr, Port, Packet),
                    gen_udp:close(Sock),
                    case R of
                        ok ->
                            audit(<<"knock.sent">>, Name, #{host => Host, port => Port}),
                            {ok, #{peer => Name, host => Host, address => list_to_binary(inet:ntoa(Addr)), port => Port,
                                   ttl_s => Ttl}};
                        {error, Why} -> {error, reason(Why)}
                    end;
                {error, Why} -> {error, <<"cannot resolve ", Host/binary, ": ", (reason(Why))/binary>>}
            end
    end.

resolve(Host) ->
    H = binary_to_list(Host),
    case inet:parse_address(H) of
        {ok, A} -> {ok, A};
        _ ->
            case inet:getaddr(H, inet) of
                {ok, A} -> {ok, A};
                _ -> inet:getaddr(H, inet6)
            end
    end.

%% -- keys and peers ---------------------------------------------------------------

key_file() ->
    case application:get_env(knock, key_file) of
        {ok, F} when F =/= undefined -> F;
        _ ->
            Dir = case os:getenv("ANTODON_DATA_DIR") of D when is_list(D), D =/= "" -> D; _ -> "/var/lib/antodon" end,
            filename:join([Dir, "knock", "ed25519.key"])
    end.

peers_file() -> application:get_env(knock, peers_file, "/etc/antodon/knock-peers").

peers() ->
    case file:read_file(peers_file()) of
        {ok, B} -> knock_wire:parse_peers(B);
        {error, _} -> {[], []}
    end.

%% The key pair in File (the private key's 32 bytes, then the public key's),
%% made if missing.
-spec load_key(file:filename()) -> {binary(), binary()}.
load_key(File) ->
    case file:read_file(File) of
        {ok, <<Priv:32/binary, Pub:32/binary>>} -> {Priv, Pub};
        {ok, _} -> error({bad_key_file, File});
        {error, Why} when Why =/= enoent -> error({cannot_read, File, Why});
        {error, enoent} ->
            {Pub, Priv} = crypto:generate_key(eddsa, ed25519),
            ok = filelib:ensure_dir(File),
            Tmp = File ++ ".tmp",
            ok = file:write_file(Tmp, <<>>),
            %% 0600 where allowed; in the node's unit, eperm (change_mode
            %% calls chown too, which the filter refuses): the umask's 0640 stays
            Mode = case file:change_mode(Tmp, 8#600) of
                ok -> <<"0600">>;
                {error, Why} -> <<"the umask's (chmod: ", (atom_to_binary(Why))/binary, ")">>
            end,
            ok = file:write_file(Tmp, <<Priv/binary, Pub/binary>>),
            ok = file:rename(Tmp, File),
            logger:notice("[knock] a key pair made: ~s, mode ~s", [File, Mode]),
            {Priv, Pub}
    end.

host_name() -> list_to_binary(element(2, inet:gethostname())).
