%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% respond_helper.erl — the node's side of antodon-helper (spec §13; R0
%% W7.1): JSON lines over its Unix socket (ANTODON_HELPER_SOCKET, else the
%% respond app env helper_socket, default /run/antodon/helper.sock).
%%
%%   {ok, Result} | {error, {Code, Message}} | {error, unavailable} =
%%       respond_helper:call(<<"block_ip">>, #{ip => ..., ttl_s => ...})
%%
%% One request at a time on one connection, opened on first use and again
%% after any failure (the helper restarts, the node does not notice until
%% it writes). A call waits at most timeout_ms (10 s).
%%
%%   call_once(Action, Params, TimeoutMs) — a slow, large read (the
%%   firewall audit's snapshots, up to 16 MB): on a connection of its own,
%%   in the caller, so blocks and unblocks never wait behind it.
-module(respond_helper).
-behaviour(gen_server).

-export([start_link/0, start_link/1, call/2, call_once/3, ping/0, firewall_state/0, socket_path/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

-spec call(binary(), map()) -> {ok, map()} | {error, term()}.
call(Action, Params) ->
    case whereis(?MODULE) of
        undefined -> {error, unavailable};
        _ -> gen_server:call(?MODULE, {call, Action, Params}, timeout() + 1000)
    end.

-define(MAX_REPLY, 16 * 1024 * 1024).

-spec call_once(binary(), map(), pos_integer()) -> {ok, term()} | {error, term()}.
call_once(Action, Params, TimeoutMs) ->
    Path = case whereis(?MODULE) of
        undefined -> socket_path();
        _ -> gen_server:call(?MODULE, path)
    end,
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    case gen_tcp:connect({local, Path}, 0, [local, binary, {packet, raw}, {active, false}], 5000) of
        {ok, Sock} ->
            try
                ok = gen_tcp:send(Sock, [json:encode(#{<<"id">> => 1, <<"action">> => Action, <<"params">> => Params}), $\n]),
                case read_line(Sock, Deadline, []) of
                    {ok, Bin} -> decode(Bin);
                    {error, _} = E -> E
                end
            catch _:Why -> {error, Why}
            after gen_tcp:close(Sock)
            end;
        {error, Why} -> {error, {unavailable, Why}}
    end.

read_line(Sock, Deadline, Acc) ->
    Left = Deadline - erlang:monotonic_time(millisecond),
    case Left > 0 andalso gen_tcp:recv(Sock, 0, Left) of
        false -> {error, timeout};
        {ok, Data} ->
            case binary:split(Data, <<"\n">>) of
                [Line, _] -> {ok, iolist_to_binary(lists:reverse([Line | Acc]))};
                [_] ->
                    Acc1 = [Data | Acc],
                    case iolist_size(Acc1) > ?MAX_REPLY of
                        true -> {error, too_large};
                        false -> read_line(Sock, Deadline, Acc1)
                    end
            end;
        {error, _} = E -> E
    end.

decode(Bin) ->
    try json:decode(Bin) of
        #{<<"ok">> := true, <<"result">> := R} -> {ok, R};
        #{<<"ok">> := false, <<"error">> := #{<<"code">> := C, <<"message">> := M}} -> {error, {C, M}};
        Other -> {error, {unexpected, Other}}
    catch _:_ -> {error, not_json}
    end.

ping() -> call(<<"ping">>, #{}).
firewall_state() -> call(<<"firewall_state">>, #{}).

-spec socket_path() -> string().
socket_path() ->
    case os:getenv("ANTODON_HELPER_SOCKET") of
        P when is_list(P), P =/= "" -> P;
        _ -> application:get_env(respond, helper_socket, "/run/antodon/helper.sock")
    end.

%% -- gen_server -------------------------------------------------------------------

init(Opts) ->
    {ok, #{path => maps:get(socket, Opts, socket_path()), sock => undefined, next => 1}}.

handle_call(path, _From, S) -> {reply, maps:get(path, S), S};
handle_call({call, Action, Params}, _From, S) ->
    case connected(S) of
        {ok, S1} ->
            case exchange(Action, Params, S1) of
                {ok, Reply, S2} -> {reply, Reply, S2};
                {error, Why, S2} ->
                    logger:warning("[respond_helper] ~s failed: ~0p", [Action, Why]),
                    {reply, {error, unavailable}, close(S2)}
            end;
        {error, Why} ->
            logger:warning("[respond_helper] cannot reach the helper at ~s: ~0p", [maps:get(path, S), Why]),
            {reply, {error, unavailable}, S}
    end.

handle_cast(_Msg, S) -> {noreply, S}.
handle_info(_Msg, S) -> {noreply, S}.
terminate(_Reason, S) -> _ = close(S), ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% -- Internal -----------------------------------------------------------------

connected(#{sock := undefined, path := Path} = S) ->
    case gen_tcp:connect({local, Path}, 0, [local, binary, {packet, line}, {active, false},
                                            {buffer, 128 * 1024}], 5000) of
        {ok, Sock} -> {ok, S#{sock := Sock}};
        {error, _} = E -> E
    end;
connected(S) -> {ok, S}.

exchange(Action, Params, #{sock := Sock, next := N} = S) ->
    Line = [json:encode(#{<<"id">> => N, <<"action">> => Action, <<"params">> => Params}), $\n],
    case gen_tcp:send(Sock, Line) of
        ok ->
            case gen_tcp:recv(Sock, 0, timeout()) of
                {ok, Bin} ->
                    S1 = S#{next := N + 1},
                    try json:decode(string:trim(Bin, trailing)) of
                        #{<<"ok">> := true, <<"result">> := R} -> {ok, {ok, R}, S1};
                        #{<<"ok">> := false, <<"error">> := #{<<"code">> := C, <<"message">> := M}} ->
                            {ok, {error, {C, M}}, S1};
                        Other -> {error, {unexpected, Other}, S1}
                    catch _:_ -> {error, not_json, S1}
                    end;
                {error, _} = E -> {error, E, S}
            end;
        {error, _} = E -> {error, E, S}
    end.

close(#{sock := undefined} = S) -> S;
close(#{sock := Sock} = S) -> catch gen_tcp:close(Sock), S#{sock := undefined}.

timeout() -> application:get_env(respond, timeout_ms, 10_000).
