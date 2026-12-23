%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% collect_sockets.erl — listening ports and outbound connections (spec
%% FR-TC-01, R0: polling /proc/net/{tcp,tcp6,udp,udp6} every poll_ms, 10 s).
%%
%% Records (the first poll is a baseline, no records):
%%   listen_opened / listen_closed   a TCP listener or bound UDP socket
%%                                    appeared / went: proto, ip, port, uid
%%   outbound_new                     an established TCP connection from a
%%                                    local port that is not listening, to a
%%                                    destination (ip, port) not seen in the
%%                                    last dest_ttl_ms (24 h): proto, src and
%%                                    dst ip/port, uid
%% The owning process is not known without reading other users' /proc/PID/fd
%% (R1's eBPF collector has it); uid is. At most max_destinations (100,000)
%% destinations are remembered, oldest forgotten first.
-module(collect_sockets).
-behaviour(gen_server).

-export([start_link/0, start_link/1, status/0, parse/2, addr/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(LISTEN, 16#0A).
-define(ESTABLISHED, 16#01).
-define(UDP_UNCONN, 16#07).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

-spec status() -> map().
status() -> gen_server:call(?MODULE, status).

init(Opts) ->
    Get = fun(K, D) -> maps:get(K, Opts, application:get_env(collect, K, D)) end,
    S = #{net => Get(net_root, "/proc/net"), poll_ms => Get(sockets_poll_ms, 10_000),
          ttl => Get(dest_ttl_ms, 86_400_000), max_dest => Get(max_destinations, 100_000),
          sink => Get(sink, {collect_ingest, deliver}), host => host(),
          listeners => undefined, dests => #{},
          counts => #{polls => 0, listen_opened => 0, listen_closed => 0, outbound_new => 0,
                      delivered => 0, dropped => 0, last_ok => null, last_drop => null}},
    self() ! poll,
    {ok, S}.

handle_call(status, _From, #{counts := C, listeners := L, dests := D} = S) ->
    {reply, C#{listening => case L of undefined -> 0; _ -> map_size(L) end, destinations => map_size(D),
               poll_ms => maps:get(poll_ms, S)}, S};
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_request}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info(poll, #{poll_ms := Ms} = S) ->
    erlang:send_after(Ms, self(), poll),
    {noreply, poll(S)};
handle_info(_Msg, S) ->
    {noreply, S}.

terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% -- Polling ------------------------------------------------------------------

poll(#{net := Net, listeners := Old, counts := C} = S) ->
    Socks = lists:append([parse(P, read(filename:join(Net, atom_to_list(P)))) || P <- [tcp, tcp6, udp, udp6]]),
    Listen = maps:from_list([{{proto(P), Ip, Port}, Uid} || #{proto := P, state := St, local := {Ip, Port}, uid := Uid} <- Socks,
                                                             St =:= ?LISTEN orelse St =:= ?UDP_UNCONN, Port =/= 0]),
    ListenPorts = sets:from_list([Port || {_, _, Port} <- maps:keys(Listen)]),
    Now = os:system_time(millisecond),
    Out = [Sock || #{proto := P, state := ?ESTABLISHED, local := {_, LPort}} = Sock <- Socks,
                   proto(P) =:= tcp, not sets:is_element(LPort, ListenPorts)],
    C1 = C#{polls := maps:get(polls, C) + 1, last_ok := erlang:system_time(millisecond)},
    case Old of
        undefined ->
            %% the baseline: what listens and where we already talk to
            Dests = maps:from_list([{dest(Sock), Now} || Sock <- Out]),
            S#{listeners := Listen, dests := Dests, counts := C1};
        _ ->
            Opened = [{K, U} || {K, U} <- maps:to_list(Listen), not maps:is_key(K, Old)],
            Closed = [{K, U} || {K, U} <- maps:to_list(Old), not maps:is_key(K, Listen)],
            {NewOut, Dests} = new_destinations(Out, maps:get(dests, S), Now, S),
            Records = [listen_record(listen_opened, K, U, S) || {K, U} <- Opened]
                      ++ [listen_record(listen_closed, K, U, S) || {K, U} <- Closed]
                      ++ [outbound_record(Sock, S) || Sock <- NewOut],
            C2 = C1#{listen_opened := maps:get(listen_opened, C1) + length(Opened),
                     listen_closed := maps:get(listen_closed, C1) + length(Closed),
                     outbound_new := maps:get(outbound_new, C1) + length(NewOut)},
            S#{listeners := Listen, dests := Dests, counts := deliver(Records, S, C2)}
    end.

new_destinations(Out, Dests0, Now, #{ttl := Ttl, max_dest := Max}) ->
    Fresh = maps:filter(fun(_, Seen) -> Now - Seen < Ttl end, Dests0),
    {New, Dests1} = lists:foldl(fun(Sock, {Acc, D}) ->
                        K = dest(Sock),
                        case maps:is_key(K, D) of
                            true -> {Acc, D#{K := Now}};
                            false -> {[Sock | Acc], D#{K => Now}}
                        end
                    end, {[], Fresh}, Out),
    Dests = case map_size(Dests1) > Max of
        true -> maps:from_list(lists:nthtail(map_size(Dests1) - Max, lists:keysort(2, maps:to_list(Dests1))));
        false -> Dests1
    end,
    {lists:reverse(lists:usort(fun(A, B) -> dest(A) =< dest(B) end, New)), Dests}.

dest(#{remote := {Ip, Port}}) -> {Ip, Port}.

deliver([], _S, C) -> C;
deliver(Records, #{sink := {M, F}}, C) ->
    case catch M:F(Records) of
        ok -> C#{delivered := maps:get(delivered, C) + length(Records)};
        Other ->
            logger:warning("[collect_sockets] the sink refused ~b records: ~0p", [length(Records), Other]),
            C#{dropped := maps:get(dropped, C) + length(Records), last_drop := erlang:system_time(millisecond)}
    end.

listen_record(Type, {Proto, Ip, Port}, Uid, #{host := Host}) ->
    Verb = case Type of listen_opened -> <<"now listening">>; listen_closed -> <<"no longer listening">> end,
    #{source => sockets, type => Type, outcome => null, time => os:system_time(millisecond), host => Host,
      ident => <<"sockets">>,
      message => iolist_to_binary([atom_to_binary(Proto), <<" ">>, Ip, <<":">>, integer_to_binary(Port), <<" ">>, Verb]),
      fields => #{proto => Proto, ip => Ip, port => Port, uid => Uid, user => user(Uid),
                  all_interfaces => Ip =:= <<"0.0.0.0">> orelse Ip =:= <<"::">>}}.

outbound_record(#{local := {LIp, LPort}, remote := {RIp, RPort}, uid := Uid}, #{host := Host}) ->
    #{source => sockets, type => outbound_new, outcome => null, time => os:system_time(millisecond), host => Host,
      ident => <<"sockets">>,
      message => iolist_to_binary([<<"new outbound connection to ">>, RIp, <<":">>, integer_to_binary(RPort)]),
      fields => #{proto => tcp, src_ip => LIp, src_port => LPort, dst_ip => RIp, dst_port => RPort,
                  uid => Uid, user => user(Uid)}}.

user(null) -> null;
user(Uid) -> collect_users:name(Uid).

%% -- /proc/net parsing ---------------------------------------------------------

%% One /proc/net/{tcp,tcp6,udp,udp6} file → [#{proto, local, remote, state, uid, inode}].
-spec parse(atom(), binary()) -> [map()].
parse(Proto, Bin) ->
    [Sock || L <- tl_safe(binary:split(Bin, <<"\n">>, [global, trim_all])), {ok, Sock} <- [line(Proto, L)]].

tl_safe([]) -> [];
tl_safe([_Header | Rest]) -> Rest.

line(Proto, L) ->
    case binary:split(L, <<" ">>, [global, trim_all]) of
        [_Sl, Local, Remote, St, _Q, _Tr, _Rt, Uid, _To, Inode | _] ->
            try
                {ok, #{proto => Proto, local => addr(Local), remote => addr(Remote),
                       state => binary_to_integer(St, 16), uid => binary_to_integer(Uid),
                       inode => binary_to_integer(Inode)}}
            catch _:_ -> skip
            end;
        _ -> skip
    end.

%% "0100007F:0016" → {<<"127.0.0.1">>, 22}; IPv6 as four little-endian words.
-spec addr(binary()) -> {binary(), non_neg_integer()}.
addr(B) ->
    [Hex, PortHex] = binary:split(B, <<":">>),
    Port = binary_to_integer(PortHex, 16),
    Ip = case byte_size(Hex) of
        8 ->
            <<A, Bb, C, D>> = <<(binary_to_integer(Hex, 16)):32/little>>,
            {A, Bb, C, D};
        32 ->
            Words = [binary_to_integer(binary:part(Hex, I * 8, 8), 16) || I <- lists:seq(0, 3)],
            Bytes = << <<W:32/little>> || W <- Words >>,
            <<A:16, Bb:16, C:16, D:16, E:16, F:16, G:16, H:16>> = Bytes,
            normalise_v6({A, Bb, C, D, E, F, G, H})
    end,
    {list_to_binary(inet:ntoa(Ip)), Port}.

%% IPv4-mapped IPv6 (::ffff:a.b.c.d) reads as plain IPv4.
normalise_v6({0, 0, 0, 0, 0, 16#ffff, Hi, Lo}) -> {Hi bsr 8, Hi band 255, Lo bsr 8, Lo band 255};
normalise_v6(T) -> T.

proto(tcp6) -> tcp;
proto(udp6) -> udp;
proto(P) -> P.

read(Path) ->
    case file:read_file(Path) of
        {ok, B} -> B;
        _ -> <<>>
    end.

host() ->
    {ok, H} = inet:gethostname(),
    list_to_binary(H).
