%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_flows.erl — who this host talks to inside the system, for the fleet
%% controller's dependency graph (docs/design/ese-system-protection.md, step
%% 4: lateral movement, blast radius):
%%
%%   in    a successful login from an internal address (OCSF Authentication,
%%         status success: SSH's "Accepted ... from")
%%   out   a new outbound TCP connection to an internal address (OCSF Network
%%         Activity, outbound: collect_sockets' outbound_new)
%%
%% Internal: RFC 1918, 100.64.0.0/10 (CGNAT, VPNs), fc00::/7; never loopback.
%% Kept for 24 hours per (direction, peer, port), at most 5,000, oldest
%% forgotten first. detect_rules hands every event over (observe/1); flows/0
%% is what the host reports (GET /api/v1/system/report).
-module(detect_flows).
-behaviour(gen_server).

-export([start_link/0, start_link/1, observe/1, flows/0, flow/1, internal/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TTL_MS, 86_400_000).
-define(MAX, 5000).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

%% An OCSF event: kept if it is a flow.
-spec observe(map()) -> ok.
observe(E) ->
    case flow(E) of
        none -> ok;
        F ->
            case whereis(?MODULE) of
                undefined -> ok;
                _ -> gen_server:cast(?MODULE, {flow, F})
            end
    end.

%% [#{dir => in | out, peer, port, service, user, first, last, n}]
-spec flows() -> [map()].
flows() ->
    case whereis(?MODULE) of
        undefined -> [];
        _ -> gen_server:call(?MODULE, flows)
    end.

%% The flow in an event (pure), or none.
-spec flow(map()) -> map() | none.
flow(#{<<"class_uid">> := 3002, <<"status_id">> := 1, <<"src_endpoint">> := #{<<"ip">> := Ip}} = E) when is_binary(Ip) ->
    case internal(Ip) of
        true -> #{dir => in, peer => Ip, port => 22, service => <<"ssh">>,
                  user => get_in([<<"user">>, <<"name">>], E), time => time(E)};
        false -> none
    end;
flow(#{<<"class_uid">> := 4001, <<"connection_info">> := #{<<"direction_id">> := 2},
       <<"dst_endpoint">> := #{<<"ip">> := Ip, <<"port">> := Port}} = E) when is_binary(Ip) ->
    case internal(Ip) of
        true -> #{dir => out, peer => Ip, port => Port, service => null, user => null, time => time(E)};
        false -> none
    end;
flow(_) -> none.

%% Is the address inside a system (private, CGNAT, ULA), not loopback?
-spec internal(binary()) -> boolean().
internal(Ip) ->
    case inet:parse_address(binary_to_list(Ip)) of
        {ok, {10, _, _, _}} -> true;
        {ok, {172, B, _, _}} when B >= 16, B =< 31 -> true;
        {ok, {192, 168, _, _}} -> true;
        {ok, {100, B, _, _}} when B >= 64, B =< 127 -> true;
        {ok, {A, _, _, _, _, _, _, _}} when A band 16#fe00 =:= 16#fc00 -> true;
        _ -> false
    end.

%% -- gen_server ----------------------------------------------------------------------

init(_Opts) -> {ok, #{flows => #{}}}.

handle_call(flows, _From, #{flows := Fs} = S) ->
    Now = erlang:system_time(millisecond),
    Keep = maps:filter(fun(_, #{last := L}) -> L > Now - ?TTL_MS end, Fs),
    {reply, [F#{dir => D, peer => P, port => Po} || {{D, P, Po}, F} <- maps:to_list(Keep)], S#{flows := Keep}}.

handle_cast({flow, #{dir := D, peer := P, port := Po, time := T} = F}, #{flows := Fs} = S) ->
    Key = {D, P, Po},
    V = case maps:find(Key, Fs) of
        {ok, Old} -> Old#{last := max(T, maps:get(last, Old)), n := maps:get(n, Old) + 1,
                          user := case maps:get(user, F) of null -> maps:get(user, Old); U -> U end};
        error -> #{first => T, last => T, n => 1, service => maps:get(service, F), user => maps:get(user, F)}
    end,
    {noreply, S#{flows := cap(Fs#{Key => V})}}.

handle_info(_Msg, S) -> {noreply, S}.
terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

cap(Fs) when map_size(Fs) =< ?MAX -> Fs;
cap(Fs) ->
    maps:from_list(lists:sublist(lists:sort(fun({_, #{last := A}}, {_, #{last := B}}) -> A >= B end, maps:to_list(Fs)), ?MAX)).

time(E) ->
    case maps:get(<<"time">>, E, undefined) of
        T when is_integer(T) -> T;
        _ -> erlang:system_time(millisecond)
    end.

get_in([], V) -> V;
get_in([K | Ks], M) when is_map(M) -> get_in(Ks, maps:get(K, M, null));
get_in(_, _) -> null.
