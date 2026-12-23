%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_correlate.erl — Sigma correlation rules (R0 W5.3): what many hits
%% of base rules mean together, per group (e.g. per source address) within
%% a time span.
%%
%%   {"id", "title", "level", "correlation": {
%%      "type": "event_count" | "value_count" | "temporal_ordered",
%%      "rules": [base rule names or ids], "group-by": [fields],
%%      "timespan": "5m", "condition": {"gte": 20} (value_count adds "field"),
%%      "generate": false}}
%%
%%   event_count       at least N hits per group in the span (brute force)
%%   value_count       at least N distinct values of a field (password spray:
%%                     distinct users per source)
%%   temporal_ordered  the rules' hits in this order within the span (a
%%                     success after failures)
%% Operators: gte gt lte lt eq (event_count and value_count; lte/lt fire at
%% the end of a span, so R0 accepts gte, gt and eq only).
%%
%% generate (default false, as in Sigma): the base rules a correlation uses
%% raise no findings of their own. A correlation fires once per group and
%% span, then waits for the span to pass. Memory is bounded: at most
%% max_groups (10,000) groups per correlation, the least recently seen
%% dropped first; and per group at most what its condition needs: the
%% latest N+1 times (event_count), the latest time of at most N+1 distinct
%% values (value_count). An attacker trying for an hour kept every one of
%% its times in the hour's span, and each new one went through all of them
%% (found in the protection simulation). Time is the event's OCSF time, so a
%% replay correlates as the original did.
-module(detect_correlate).

-export([compile/3, new_state/0, hit/4, prune/2, timespan/1]).

-define(TYPES, [<<"event_count">>, <<"value_count">>, <<"temporal_ordered">>]).
-define(MAX_GROUPS, 10_000).
-define(KEEP_EVENTS, 10).

%% A correlation rule, its base rules found among Bases (#{NameOrId => Id}).
-spec compile(map(), #{binary() => binary()}, map()) -> {ok, map()} | {error, binary()}.
compile(#{<<"correlation">> := C} = R, Bases, Map) when is_map(C) ->
    try
        Id = req_bin(<<"id">>, R),
        Title = req_bin(<<"title">>, R),
        Type = maps:get(<<"type">>, C, undefined),
        lists:member(Type, ?TYPES) orelse throw(<<"unsupported correlation type: ", (to_bin(Type))/binary>>),
        Refs = maps:get(<<"rules">>, C, []),
        (is_list(Refs) andalso Refs =/= []) orelse throw(<<"correlation.rules must name base rules">>),
        RuleIds = [case maps:find(Ref, Bases) of
                       {ok, BId} -> BId;
                       error -> throw(<<"correlation names an unknown rule: ", (to_bin(Ref))/binary>>)
                   end || Ref <- Refs],
        Type =/= <<"temporal_ordered">> orelse length(RuleIds) >= 2
            orelse throw(<<"temporal_ordered needs at least two rules">>),
        Group = [path(F, Map) || F <- maps:get(<<"group-by">>, C, [])],
        Span = timespan(maps:get(<<"timespan">>, C, undefined)),
        {Op, N, Field} = condition(Type, maps:get(<<"condition">>, C, #{}), Map),
        Level = maps:get(<<"level">>, R, <<"medium">>),
        {ok, #{id => Id, title => Title, level => Level, tags => maps:get(<<"tags">>, R, []),
               description => maps:get(<<"description">>, R, <<>>), name => maps:get(<<"name">>, R, null),
               type => binary_to_atom(Type), rules => RuleIds, group_by => Group, span => Span,
               op => Op, n => N, field => Field, generate => maps:get(<<"generate">>, C, false) =:= true,
               response => detect_sigma:response(R), stage => detect_sigma:stage(R), correlation => true,
               %% hits from a proxy's address (proxies.list) are dropped: one proxy
               %% carries many visitors, its volume is theirs (the flood rule)
               ignore_proxies => maps:get(<<"x-antodon-ignore-proxies">>, R, false) =:= true}}
    catch throw:Why when is_binary(Why) -> {error, Why}
    end;
compile(_, _, _) ->
    {error, <<"not a correlation rule">>}.

condition(<<"temporal_ordered">>, _, _Map) ->
    {gte, 1, undefined};
condition(Type, C, Map) when is_map(C) ->
    Field = case Type of
        <<"value_count">> ->
            case maps:get(<<"field">>, C, undefined) of
                F when is_binary(F) -> path(F, Map);
                _ -> throw(<<"value_count needs condition.field">>)
            end;
        _ -> undefined
    end,
    case [{K, V} || {K, V} <- maps:to_list(maps:remove(<<"field">>, C))] of
        [{Op, N}] when is_integer(N), N >= 1 ->
            lists:member(Op, [<<"gte">>, <<"gt">>, <<"eq">>])
                orelse throw(<<"condition operator not supported in R0: ", Op/binary>>),
            {binary_to_atom(Op), N, Field};
        _ -> throw(<<"condition must be one operator with a whole number, e.g. {\"gte\": 20}">>)
    end;
condition(_, _, _) ->
    throw(<<"condition must be an object">>).

%% "30s", "5m", "1h", "1d" → ms
-spec timespan(term()) -> pos_integer().
timespan(T) when is_binary(T) ->
    case re:run(T, <<"^(\\d+)([smhd])$">>, [{capture, all_but_first, binary}]) of
        {match, [N, U]} when N =/= <<"0">> ->
            binary_to_integer(N) * case U of <<"s">> -> 1000; <<"m">> -> 60_000; <<"h">> -> 3_600_000;
                                             <<"d">> -> 86_400_000 end;
        _ -> throw(<<"timespan must be like 30s, 5m, 1h or 1d">>)
    end;
timespan(_) -> throw(<<"timespan is missing">>).

%% -- Runtime ------------------------------------------------------------------
%% State: #{CorrId => #{GroupKey => Group}}, Group = #{times, values, last,
%% fired_until, events, seen (temporal: rule id => last time)}.

-spec new_state() -> map().
new_state() -> #{}.

%% A base rule hit (BaseId, event E) for correlation Corr: {Fired | none, State}.
%% Fired: #{group, count, first, last, events, value}.
-spec hit(map(), binary(), map(), map()) -> {map() | none, map()}.
hit(#{id := CId, group_by := GB, span := Span} = Corr, BaseId, E, State) ->
    Key = [get_in(P, E) || P <- GB],
    case lists:member(undefined, Key) of
        true -> {none, State};                              %% not groupable: no field
        false ->
            T = event_time(E),
            Groups0 = maps:get(CId, State, #{}),
            G0 = maps:get(Key, Groups0, #{times => [], values => #{}, last => T, fired_until => 0,
                                          events => [], seen => #{}}),
            G1 = trim(G0#{last := max(T, maps:get(last, G0))}, T - Span),
            {Fired, G2} = step(Corr, BaseId, E, T, G1),
            Groups = bound(Groups0#{Key => G2}),
            {case Fired of none -> none; _ -> Fired#{group => group_map(GB, Key)} end, State#{CId => Groups}}
    end.

step(#{type := temporal_ordered, rules := Order, span := Span}, BaseId, E, T, #{seen := Seen} = G) ->
    Seen1 = Seen#{BaseId => T},
    G1 = G#{seen := Seen1, events := keep_event(E, maps:get(events, G))},
    Times = [maps:get(R, Seen1, undefined) || R <- Order],
    Ordered = not lists:member(undefined, Times) andalso lists:sort(Times) =:= Times
                  andalso lists:last(Times) - hd(Times) =< Span andalso BaseId =:= lists:last(Order),
    fire(Ordered, length(Order), T, Span, G1#{seen := case Ordered of true -> #{}; false -> Seen1 end});
step(#{type := event_count, op := Op, n := N, span := Span}, _BaseId, E, T, #{times := Ts} = G) ->
    %% the latest N+1 times answer every operator (gte, gt, eq) for N
    Ts1 = lists:sublist([T | Ts], N + 1),
    G1 = G#{times := Ts1, events := keep_event(E, maps:get(events, G))},
    fire(cmp(Op, length(Ts1), N), length(Ts1), T, Span, G1);
step(#{type := value_count, op := Op, n := N, span := Span, field := F}, _BaseId, E, T, #{values := Vs} = G) ->
    case get_in(F, E) of
        undefined -> {none, G};
        V ->
            %% value => its latest time, at most N+1 values (the oldest goes)
            Vs1 = bound_values((values_map(Vs))#{V => T}, N + 1),
            Distinct = map_size(Vs1),
            fire(cmp(Op, Distinct, N), Distinct, T, Span,
                 G#{values := Vs1, events := keep_event(E, maps:get(events, G))})
    end.

values_map(M) when is_map(M) -> M;
values_map(L) when is_list(L) -> maps:from_list([{V, T} || {T, V} <- lists:reverse(L)]).

bound_values(M, Max) when map_size(M) =< Max -> M;
bound_values(M, Max) ->
    maps:from_list(lists:sublist(lists:sort(fun({_, A}, {_, B}) -> A >= B end, maps:to_list(M)), Max)).

%% Fire once per span and group.
fire(true, Count, T, Span, #{fired_until := Until} = G) when T >= Until ->
    Events = lists:reverse(maps:get(events, G)),
    First = case Events of [] -> T; [E | _] -> event_time(E) end,
    {#{count => Count, first => First, last => T, events => Events}, G#{fired_until := T + Span}};
fire(_, _Count, _T, _Span, G) ->
    {none, G}.

cmp(gte, X, N) -> X >= N;
cmp(gt, X, N) -> X > N;
cmp(eq, X, N) -> X =:= N.

trim(#{times := Ts, values := Vs, events := Es} = G, From) ->
    G#{times := [T || T <- Ts, T >= From], values := maps:filter(fun(_, T) -> T >= From end, values_map(Vs)),
       events := [E || E <- Es, event_time(E) >= From]}.

keep_event(E, Es) -> lists:sublist([E | Es], ?KEEP_EVENTS).

%% At most MAX_GROUPS groups: past that, the least recently seen tenth go
%% at once. (Dropping one at a time sorted every group on every new one:
%% with many sources, e.g. a botnet, detection fell to ~230 events/s, its
%% queue grew and the node ran out of memory; found by the E7 load test.)
bound(Groups) when map_size(Groups) =< ?MAX_GROUPS -> Groups;
bound(Groups) ->
    Sorted = lists:keysort(2, [{K, maps:get(last, G)} || {K, G} <- maps:to_list(Groups)]),
    Drop = [K || {K, _} <- lists:sublist(Sorted, map_size(Groups) - ?MAX_GROUPS * 9 div 10)],
    maps:without(Drop, Groups).

%% Forget groups not seen for longer than their correlation's span.
-spec prune(map(), integer()) -> map().
prune(State, Now) ->
    maps:map(fun(_CId, Groups) ->
                 maps:filter(fun(_, #{last := L, fired_until := U}) -> Now - L < 86_400_000 andalso
                                                                       (Now < U orelse Now - L < 3_600_000) end,
                             Groups)
             end, State).

group_map(GB, Key) ->
    maps:from_list([{iolist_to_binary(lists:join(<<".">>, P)), V} || {P, V} <- lists:zip(GB, Key)]).

event_time(#{<<"time">> := T}) when is_integer(T) -> T;
event_time(_) -> erlang:system_time(millisecond).

path(Field, #{<<"fields">> := Fields}) ->
    P = maps:get(Field, Fields, Field),
    Parts = binary:split(P, <<".">>, [global]),
    lists:all(fun(X) -> re:run(X, <<"^[a-z][a-z0-9_]*$">>, [{capture, none}]) =:= match end, Parts)
        orelse throw(<<"unknown field: ", Field/binary>>),
    Parts.

get_in([], V) -> V;
get_in([K | Rest], M) when is_map(M) ->
    case maps:find(K, M) of {ok, V} -> get_in(Rest, V); error -> undefined end;
get_in(_, _) -> undefined.

req_bin(K, M) ->
    case maps:get(K, M, undefined) of
        V when is_binary(V), V =/= <<>> -> V;
        _ -> throw(<<"missing ", K/binary>>)
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(T) -> iolist_to_binary(io_lib:format("~0p", [T])).
