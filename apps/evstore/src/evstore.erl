%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% evstore.erl — Antodon's event store: append-only segments of compressed
%% blocks with a block index (spec §10.2), pure OTP. The API; the work is
%% in evstore_writer (writes) and evstore_index (the block index).
%%
%%   {ok, [Seq]} = evstore:append([OcsfEvent, ...])    durable when it returns
%%   ok = evstore:append_async(Events)                 written in the next batch
%%   {ok, #{events := _, next := _}} = evstore:query(Filter, Opts)
%%
%% Back-pressure: past max_queue messages waiting at the writer (evstore
%% app env, default 5000) appends answer {error, busy} and are counted as
%% dropped: never lost silently (FR-TC-06).
-module(evstore).
-behaviour(antodon_event_store).

-export([append/1, append_async/1, query/2, status/0, seal/0, open_records/0, read_block/1, dir/0]).
-export([count/2, counts/0, init_counters/0]).

-define(COUNTERS, [stored, lost, invalid, busy]).

-spec append([map()]) -> {ok, [pos_integer()]} | {error, term()}.
append(Events) ->
    case busy() of
        true -> count(busy, len(Events)), {error, busy};
        false -> gen_server:call(evstore_writer, {append, Events}, 60_000)
    end.

-spec append_async([map()]) -> ok | {error, busy}.
append_async(Events) ->
    case busy() of
        true -> count(busy, len(Events)), {error, busy};
        false -> gen_server:cast(evstore_writer, {append, Events})
    end.

%% Events matching Filter, a page at a time (see evstore_query for the
%% filter and options).
-spec query(map(), map()) -> {ok, map()} | {error, term()}.
query(Filter, Opts) -> evstore_query:run(Filter, Opts).

-spec status() -> map().
status() ->
    W = gen_server:call(evstore_writer, status),
    R = case whereis(evstore_retention) of undefined -> #{}; _ -> evstore_retention:status() end,
    W#{counts => counts(), index_loaded => evstore_index:loaded(), retention => R}.

%% Seal the open block now (operator action and tests).
-spec seal() -> ok | {error, term()}.
seal() -> gen_server:call(evstore_writer, seal, 60_000).

%% The events not sealed yet: {Day, [{Seq, Time, Event}]}.
-spec open_records() -> {binary(), [tuple()]} | [].
open_records() -> gen_server:call(evstore_writer, open_records).

%% The records of a sealed block, from its index entry.
-spec read_block(evstore_index:entry()) -> {ok, [{pos_integer(), integer(), map()}]} | {error, term()}.
read_block(#{day := Day, seg := Seg, offset := Off, len := Len}) ->
    case dir() of
        undefined -> {error, no_store};
        Dir ->
            Path = filename:join([Dir, Day, io_lib:format("seg-~4..0B.dat", [Seg])]),
            case file:open(Path, [read, raw, binary]) of
                {ok, Fd} ->
                    try evstore_seg:read_frame(Fd, Off, Len) of
                        {ok, {block, Recs}} -> {ok, Recs};
                        {ok, _} -> {error, not_a_block};
                        {error, _} = E -> E
                    after
                        file:close(Fd)
                    end;
                {error, _} = E -> E
            end
    end.

%% Where events are stored: ANTODON_EVENTS_DIR, else the evstore app env
%% `dir`; undefined: not stored.
-spec dir() -> file:filename() | undefined.
dir() ->
    case os:getenv("ANTODON_EVENTS_DIR") of
        D when is_list(D), D =/= "" -> D;
        _ -> application:get_env(evstore, dir, undefined)
    end.

%% -- Counters -------------------------------------------------------------------

-spec init_counters() -> ok.
init_counters() ->
    persistent_term:put({?MODULE, counters}, counters:new(length(?COUNTERS), [write_concurrency])).

-spec count(atom(), non_neg_integer()) -> ok.
count(Kind, N) ->
    case persistent_term:get({?MODULE, counters}, undefined) of
        undefined -> ok;
        Ref -> counters:add(Ref, index(Kind, ?COUNTERS, 1), N)
    end.

-spec counts() -> #{atom() => non_neg_integer()}.
counts() ->
    case persistent_term:get({?MODULE, counters}, undefined) of
        undefined -> maps:from_list([{K, 0} || K <- ?COUNTERS]);
        Ref -> maps:from_list([{K, counters:get(Ref, I)} || {K, I} <- lists:zip(?COUNTERS, lists:seq(1, length(?COUNTERS)))])
    end.

%% -- Internal -------------------------------------------------------------------

busy() ->
    case whereis(evstore_writer) of
        undefined -> false;
        Pid ->
            {message_queue_len, N} = process_info(Pid, message_queue_len),
            N > application:get_env(evstore, max_queue, 5000)
    end.

len(L) when is_list(L) -> length(L);
len(_) -> 0.

index(K, [K | _], I) -> I;
index(K, [_ | Rest], I) -> index(K, Rest, I + 1).
