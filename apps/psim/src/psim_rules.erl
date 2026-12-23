%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% psim_rules.erl — Antodon's response guards as eSE's Safety Validator rules.
%% Every block, whether a component's agent asks for it or the system's
%% coordinator does, passes them (respond_policy, respond_guard and the
%% helper's lock-out protection in the product):
%%
%%   kill_switch    the owner stopped automation: nothing is blocked
%%   never_block    the address is in a never-block network (the owner's list)
%%   owner_session  someone signed in from that address (lock-out protection)
%%   rate_guard     this component already blocked its hourly maximum
%%                  (max_auto_per_hour; short blocks, an hour or less (a flood's),
%%                  their own max_volume_per_hour, as respond_guard; a
%%                  firewall's perimeter: max_perimeter_per_hour)
%%   too_long       longer than max_hours
%%
%% A refusal is not a safety violation: the procedure goes on (violations/0
%% lists only malformed requests).
-module(psim_rules).
-behaviour(ese_rules).

-export([default_policy/0, schema/2, checks/4, violations/0, in_net/2]).

-define(TYPES, [block_ip, block_out, perimeter_block]).

default_policy() ->
    #{version => <<"antodon-r0-guards-1">>,
      kill_switch => false,
      never_block => [<<"10.20.0.0/24">>],
      max_auto_per_hour => 120,             %% the product's respond max_automatic_per_hour
      max_volume_per_hour => 600,           %% the product's respond max_volume_per_hour
      max_perimeter_per_hour => 1000,
      max_hours => 168}.

schema(#{type := T, payload := #{src := Src, hours := H}}, _P)
  when is_binary(Src), is_integer(H), H > 0 ->
    case lists:member(T, ?TYPES) of
        true -> {ok, {T, Src, H}};
        false -> {error, [malformed]}
    end;
schema(_, _) -> {error, [malformed]}.

checks(_Req, St, {T, Src, H}, P) ->
    {Recent, Max} = case {T, H =< 1} of
        {perimeter_block, _} -> {maps:get(recent, St, 0), maps:get(max_perimeter_per_hour, P)};
        {_, true} -> {maps:get(recent_volume, St, 0), maps:get(max_volume_per_hour, P, 600)};
        {_, false} -> {maps:get(recent, St, 0), maps:get(max_auto_per_hour, P)}
    end,
    {[R || {R, true} <- [{kill_switch, maps:get(kill_switch, P)},
                         {never_block, lists:any(fun(N) -> overlaps(Src, N) end, maps:get(never_block, P))},
                         {owner_session, T =:= block_ip andalso
                                         lists:any(fun(S) -> S =:= Src orelse in_net(S, Src) end, maps:get(sessions, St, []))},
                         {rate_guard, Recent >= Max},
                         {too_long, H > maps:get(max_hours, P)}]],
     #{src => Src, recent => Recent}}.

violations() -> [malformed].

%% An address in a network, or a range (a range block, as the helper's
%% range checks) overlapping it.
overlaps(Src, Net) ->
    case binary:split(Src, <<"/">>) of
        [A, _] -> in_net(A, Net) orelse in_net(hd(binary:split(Net, <<"/">>)), Src);
        [_] -> in_net(Src, Net)
    end.

%% Is the IPv4 address Addr in the network Net ("a.b.c.d/len")?
-spec in_net(binary(), binary()) -> boolean().
in_net(Addr, Net) ->
    case {ip(Addr), binary:split(Net, <<"/">>)} of
        {{ok, A}, [N, L]} ->
            case ip(N) of
                {ok, B} ->
                    Len = binary_to_integer(L),
                    Mask = (16#FFFFFFFF bsl (32 - Len)) band 16#FFFFFFFF,
                    A band Mask =:= B band Mask;
                error -> false
            end;
        _ -> false
    end.

ip(Bin) ->
    case inet:parse_ipv4strict_address(binary_to_list(Bin)) of
        {ok, {A, B, C, D}} -> {ok, (A bsl 24) bor (B bsl 16) bor (C bsl 8) bor D};
        _ -> error
    end.
