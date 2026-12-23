%% rv_fake: a meeting point for tests on one host, as the Averato Messenger's
%% (wss://…/ws/rv) behaves for a phone and the companion: {"type":"join",
%% "tokens":[…]} (each join replaces the last), {"type":"signal","token",
%% "payload"} relayed to the others on that token, {"type":"here","token"}
%% when someone else is on a token too; "ping" ignored. Nothing leaves the host.
-module(rv_fake).
-behaviour(cowboy_websocket).
-export([init/2, websocket_init/1, websocket_handle/2, websocket_info/2, terminate/3]).

-define(T, rv_fake_members).   %% {Token, Pid}

init(Req, _) -> {cowboy_websocket, Req, #{}, #{idle_timeout => 600000}}.

websocket_init(S) ->
    _ = case ets:whereis(?T) of undefined -> ets:new(?T, [named_table, public, bag]); _ -> ok end,
    {ok, S}.

websocket_handle({text, <<"ping">>}, S) -> {ok, S};
websocket_handle({text, B}, S) ->
    case catch json:decode(B) of
        #{<<"type">> := <<"join">>, <<"tokens">> := Ts} when is_list(Ts) ->
            ets:match_delete(?T, {'_', self()}),
            [ets:insert(?T, {T, self()}) || T <- Ts],
            [begin
                 Others = [P || {_, P} <- ets:lookup(?T, T), P =/= self()],
                 [P ! {send, #{<<"type">> => <<"here">>, <<"token">> => T}} || P <- Others],
                 [self() ! {send, #{<<"type">> => <<"here">>, <<"token">> => T}} || Others =/= []]
             end || T <- Ts],
            {ok, S};
        #{<<"type">> := <<"signal">>, <<"token">> := T, <<"payload">> := P} ->
            [O ! {send, #{<<"type">> => <<"signal">>, <<"token">> => T, <<"payload">> => P}}
             || {_, O} <- ets:lookup(?T, T), O =/= self()],
            {ok, S};
        _ -> {ok, S}
    end;
websocket_handle(_, S) -> {ok, S}.

websocket_info({send, M}, S) -> {[{text, json:encode(M)}], S};
websocket_info(_, S) -> {ok, S}.

terminate(_, _, _) -> catch ets:match_delete(?T, {'_', self()}), ok.
