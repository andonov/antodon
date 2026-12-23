%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% evstore_query.erl — finding events (spec §10.2 Queries, FR-UI-05).
%%
%%   {ok, #{events := [#{day, seq, time, event}], next := Cursor | null}} =
%%       evstore_query:run(Filter, Opts)
%%
%% Filter (all optional, all must hold):
%%   from, to        event time range, ms (default: the last 24 h)
%%   component       a component id or a list of them
%%   class_uid       an OCSF class or a list of them
%%   severity_min    lowest OCSF severity_id
%%   ip, user, hash, domain, path   a value that must be one of the event's
%%                   terms (evstore_terms; case-insensitive except user, path)
%%   text            words that must all be in the message (same tokens as
%%                   the index)
%%   fields          [{Path, Value}]: exact OCSF values, Path a list of keys
%% Opts: limit (100; at most 10,000), order desc (newest first, default) or
%% asc, cursor (the next of an earlier page).
%%
%% Order is arrival order (day, then seq), close to time order. Days are
%% directories by arrival, so a time range also looks at the day after it
%% (logs that arrive late). A block is read only if its time range, its
%% component, class and severity sets and its Bloom filter allow a match;
%% the events of a block read are then checked exactly. The open block
%% (not sealed yet) is searched in memory.
-module(evstore_query).

-export([run/2, parse_cursor/1]).

-define(DAY_MS, 86_400_000).
-define(MAX_LIMIT, 10_000).

-spec run(map(), map()) -> {ok, map()} | {error, term()}.
run(Filter0, Opts) ->
    Now = evstore_writer:now_ms(),
    Filter = Filter0#{from => maps:get(from, Filter0, Now - ?DAY_MS), to => maps:get(to, Filter0, Now)},
    Limit = min(?MAX_LIMIT, max(1, maps:get(limit, Opts, 100))),
    Order = maps:get(order, Opts, desc),
    case parse_cursor(maps:get(cursor, Opts, null)) of
        {error, _} = E -> E;
        {ok, Cursor} ->
            Days = days(Filter, Order, Cursor),
            Terms = wanted_terms(Filter),
            {Found, Stats} = scan(Days, Filter, Terms, Order, Cursor, Limit, [], #{blocks_read => 0, blocks_skipped => 0}),
            Events = [#{day => D, seq => S, time => T, event => E} || {D, S, T, E} <- Found],
            Next = case length(Found) >= Limit of
                true -> {D, S, _, _} = lists:last(Found), cursor(D, S);
                false -> null
            end,
            {ok, Stats#{events => Events, next => Next}}
    end.

%% "YYYY-MM-DD:Seq" ↔ {Day, Seq}
-spec parse_cursor(binary() | null) -> {ok, {binary(), pos_integer()} | null} | {error, invalid_cursor}.
parse_cursor(null) -> {ok, null};
parse_cursor(undefined) -> {ok, null};
parse_cursor(B) when is_binary(B) ->
    case re:run(B, <<"^(\\d{4}-\\d{2}-\\d{2}):(\\d+)$">>, [{capture, all_but_first, binary}]) of
        {match, [D, S]} -> {ok, {D, binary_to_integer(S)}};
        nomatch -> {error, invalid_cursor}
    end;
parse_cursor(_) -> {error, invalid_cursor}.

cursor(Day, Seq) -> <<Day/binary, ":", (integer_to_binary(Seq))/binary>>.

%% -- Days and blocks ----------------------------------------------------------

days(#{from := From, to := To}, Order, Cursor) ->
    First = evstore_writer:day_of(From),
    Last = evstore_writer:day_of(To + ?DAY_MS),           %% late arrivals
    Today = evstore_writer:today(),
    All = lists:usort([D || D <- [Today | evstore_index:days()], D >= First, D =< Last]),
    InOrder = case Order of asc -> All; desc -> lists:reverse(All) end,
    case Cursor of
        null -> InOrder;
        {CD, _} when Order =:= asc -> [D || D <- InOrder, D >= CD];
        {CD, _} -> [D || D <- InOrder, D =< CD]
    end.

scan([], _F, _T, _O, _C, _Limit, Acc, Stats) ->
    {lists:reverse(Acc), Stats};
scan(_Days, _F, _T, _O, _C, Limit, Acc, Stats) when length(Acc) >= Limit ->
    {lists:sublist(lists:reverse(Acc), Limit), Stats};
scan([Day | Rest], F, Terms, Order, Cursor, Limit, Acc, Stats) ->
    Blocks = case Order of
        asc -> evstore_index:entries(Day);
        desc -> lists:reverse(evstore_index:entries(Day))
    end,
    Open = open_records(Day),
    %% sealed blocks come before the open block in arrival order
    Sources = case Order of
        asc -> [{block, B} || B <- Blocks] ++ [{open, Open} || Open =/= []];
        desc -> [{open, lists:reverse(Open)} || Open =/= []] ++ [{block, B} || B <- Blocks]
    end,
    {Acc1, Stats1} = sources(Sources, Day, F, Terms, Order, Cursor, Limit, Acc, Stats),
    scan(Rest, F, Terms, Order, Cursor, Limit, Acc1, Stats1).

sources([], _Day, _F, _T, _O, _C, _Limit, Acc, Stats) -> {Acc, Stats};
sources(_S, _Day, _F, _T, _O, _C, Limit, Acc, Stats) when length(Acc) >= Limit -> {Acc, Stats};
sources([{open, Recs} | Rest], Day, F, Terms, Order, Cursor, Limit, Acc, Stats) ->
    Acc1 = take(Recs, Day, F, Terms, Order, Cursor, Limit, Acc),
    sources(Rest, Day, F, Terms, Order, Cursor, Limit, Acc1, Stats);
sources([{block, B} | Rest], Day, F, Terms, Order, Cursor, Limit, Acc, Stats) ->
    case past_cursor(B, Day, Order, Cursor) andalso may_match(B, F, Terms) of
        true ->
            Recs = case evstore:read_block(B) of
                {ok, R} -> case Order of asc -> R; desc -> lists:reverse(R) end;
                {error, Why} ->
                    logger:warning("[evstore_query] block ~s/~b@~b unreadable: ~0p",
                                   [Day, maps:get(seg, B), maps:get(offset, B), Why]),
                    []
            end,
            Acc1 = take(Recs, Day, F, Terms, Order, Cursor, Limit, Acc),
            sources(Rest, Day, F, Terms, Order, Cursor, Limit, Acc1,
                    Stats#{blocks_read := maps:get(blocks_read, Stats) + 1});
        false ->
            sources(Rest, Day, F, Terms, Order, Cursor, Limit, Acc,
                    Stats#{blocks_skipped := maps:get(blocks_skipped, Stats) + 1})
    end.

open_records(Day) ->
    case catch evstore:open_records() of
        {Day, Recs} -> Recs;
        _ -> []
    end.

%% Could this block hold a match? Its index entry says.
may_match(#{min_time := Lo, max_time := Hi} = B, #{from := From, to := To} = F, Terms) ->
    Lo =< To andalso Hi >= From
        andalso any_of(maps:get(component, F, undefined), maps:get(components, B))
        andalso any_of(maps:get(class_uid, F, undefined), maps:get(classes, B))
        andalso severity_ok(maps:get(severity_min, F, undefined), maps:get(severities, B))
        andalso lists:all(fun(T) -> evstore_bloom:member(T, maps:get(bloom, B)) end, Terms).

any_of(undefined, _) -> true;
any_of(L, Set) when is_list(L) -> lists:any(fun(X) -> lists:member(X, Set) end, L);
any_of(X, Set) -> lists:member(X, Set).

severity_ok(undefined, _) -> true;
severity_ok(Min, Severities) -> lists:any(fun(S) -> S >= Min end, Severities).

past_cursor(_B, _Day, _Order, null) -> true;
past_cursor(_B, Day, _Order, {CD, _}) when Day =/= CD -> true;
past_cursor(#{first_seq := F}, _Day, desc, {_, CS}) -> F < CS;
past_cursor(#{last_seq := L}, _Day, asc, {_, CS}) -> L > CS.

%% -- Exact checks -------------------------------------------------------------

take([], _Day, _F, _T, _O, _C, _Limit, Acc) -> Acc;
take(_Recs, _Day, _F, _T, _O, _C, Limit, Acc) when length(Acc) >= Limit -> Acc;
take([{Seq, Time, E} | Rest], Day, F, Terms, Order, Cursor, Limit, Acc) ->
    Acc1 = case after_cursor(Day, Seq, Order, Cursor) andalso matches(Time, E, F, Terms) of
        true -> [{Day, Seq, Time, E} | Acc];
        false -> Acc
    end,
    take(Rest, Day, F, Terms, Order, Cursor, Limit, Acc1).

after_cursor(_Day, _Seq, _Order, null) -> true;
after_cursor(Day, _Seq, _Order, {CD, _}) when Day =/= CD -> true;
after_cursor(_Day, Seq, asc, {_, CS}) -> Seq > CS;
after_cursor(_Day, Seq, desc, {_, CS}) -> Seq < CS.

matches(Time, E, #{from := From, to := To} = F, Terms) ->
    Time >= From andalso Time =< To
        andalso any_of(maps:get(component, F, undefined), [evstore_terms:component(E)])
        andalso any_of(maps:get(class_uid, F, undefined), [evstore_terms:class(E)])
        andalso severity_ok(maps:get(severity_min, F, undefined), [sev(E)])
        andalso terms_ok(E, Terms)
        andalso fields_ok(E, maps:get(fields, F, [])).

sev(E) -> case evstore_terms:severity(E) of null -> 0; S -> S end.

terms_ok(_E, []) -> true;
terms_ok(E, Terms) ->
    Have = evstore_terms:terms(E),
    lists:all(fun(T) -> lists:member(T, Have) end, Terms).

fields_ok(E, Fields) ->
    lists:all(fun({Path, V}) -> get(Path, E) =:= V end, Fields).

get([], V) -> V;
get([K | Rest], M) when is_map(M) ->
    case maps:find(K, M) of {ok, V} -> get(Rest, V); error -> undefined end;
get(_, _) -> undefined.

%% The terms a filter needs, as the index stores them.
wanted_terms(F) ->
    Lower = fun(V) -> string:lowercase(V) end,
    [{ip, Lower(V)} || V <- list(maps:get(ip, F, []))]
    ++ [{user, V} || V <- list(maps:get(user, F, []))]
    ++ [{hash, Lower(V)} || V <- list(maps:get(hash, F, []))]
    ++ [{dom, Lower(V)} || V <- list(maps:get(domain, F, []))]
    ++ [{path, V} || V <- list(maps:get(path, F, []))]
    ++ [{tok, W} || W <- evstore_terms:tokens(maps:get(text, F, <<>>))].

list(B) when is_binary(B) -> [B];
list(L) when is_list(L) -> L.
