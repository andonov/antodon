%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% collect_sink.erl — where collectors hand their records until the OCSF
%% stage takes them over (R0 W3.6): counts per source and type, the last
%% 500 records, and unknown messages per identifier with a sample, so the
%% parsers' coverage shows (FR-TC-02: unknown formats kept and counted).
-module(collect_sink).
-behaviour(gen_server).

-export([start_link/0, deliver/1, recent/1, counts/0, unknown/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(KEEP, 500).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec deliver([map()]) -> ok.
deliver(Records) -> gen_server:call(?MODULE, {deliver, Records}).

-spec recent(pos_integer()) -> [map()].
recent(N) -> gen_server:call(?MODULE, {recent, N}).

-spec counts() -> #{{atom(), atom()} => non_neg_integer()}.
counts() -> gen_server:call(?MODULE, counts).

%% #{Ident => {Count, SampleMessage}}
-spec unknown() -> #{binary() => {non_neg_integer(), binary()}}.
unknown() -> gen_server:call(?MODULE, unknown).

init([]) -> {ok, #{recent => queue:new(), n => 0, counts => #{}, unknown => #{}}}.

handle_call({deliver, Rs}, _From, S) ->
    {reply, ok, lists:foldl(fun add/2, S, Rs)};
handle_call({recent, N}, _From, #{recent := Q} = S) ->
    L = queue:to_list(Q),
    {reply, lists:nthtail(max(0, length(L) - N), L), S};
handle_call(counts, _From, #{counts := C} = S) ->
    {reply, C, S};
handle_call(unknown, _From, #{unknown := U} = S) ->
    {reply, U, S}.

handle_cast(_Msg, S) -> {noreply, S}.
handle_info(_Msg, S) -> {noreply, S}.
terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

add(#{source := Src, type := T} = R, #{recent := Q, n := N, counts := C, unknown := U} = S) ->
    {Q1, N1} = case N >= ?KEEP of
        true -> {queue:in(R, queue:drop(Q)), N};
        false -> {queue:in(R, Q), N + 1}
    end,
    U1 = case T of
        unknown ->
            Id = maps:get(ident, R, <<>>),
            maps:update_with(Id, fun({Cnt, Ex}) -> {Cnt + 1, Ex} end, {1, maps:get(message, R, <<>>)}, U);
        _ -> U
    end,
    S#{recent := Q1, n := N1, counts := maps:update_with({Src, T}, fun(X) -> X + 1 end, 1, C), unknown := U1}.
