%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% evstore_index.erl — the block index: one entry per sealed block, so a
%% query reads only the blocks that can hold what it looks for.
%%
%% An entry (entry/4 builds it when the writer seals a block):
%%   day, seg, offset, len      where the block's frame is
%%   count, first_seq, last_seq the events in it
%%   min_time, max_time         their OCSF times (ms)
%%   components, classes, severities   the distinct values (sorted lists)
%%   bloom                      evstore_bloom over every {Kind, Value} term
%%                              (evstore_terms: ip, user, hash, dom, path, tok)
%%
%% On disk: <day>/blocks.idx, one frame per entry, appended by the writer.
%% In memory: an ETS table keyed {Day, FirstSeq}, within one budget for all
%% days, index_cache_bytes (evstore app env, default 64 MB). The writer's
%% current day and the one before are kept by preference; older days load
%% on first use. Beyond the budget, unpinned days go first (least recently
%% used first), then pinned ones (at ceiling rates even today's entries are
%% re-read from blocks.idx when needed); the day being read is never evicted
%% under the reader. An evicted pinned day is loaded again on its next use.
-module(evstore_index).
-behaviour(gen_server).

-export([start_link/1, entry/4, add/1, entries/1, pin/1, days/0, loaded/0, forget/1, idx_path/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TAB, evstore_index).
-define(DEFAULT_BUDGET, 64 * 1024 * 1024).

-type entry() :: #{day := binary(), seg := pos_integer(), offset := non_neg_integer(),
                   len := pos_integer(), count := pos_integer(),
                   first_seq := pos_integer(), last_seq := pos_integer(),
                   min_time := integer(), max_time := integer(),
                   components := [binary()], classes := [integer()], severities := [integer()],
                   bloom := evstore_bloom:bloom()}.
-export_type([entry/0]).

start_link(Dir) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Dir, []).

%% The entry for a block of records [{Seq, Time, Event}] written at
%% Offset/Len of segment Seg of Day.
-spec entry(binary(), pos_integer(), {non_neg_integer(), pos_integer()}, [{pos_integer(), integer(), map()}]) -> entry().
entry(Day, Seg, {Offset, Len}, [_ | _] = Recs) ->
    Seqs = [S || {S, _, _} <- Recs],
    Times = [T || {_, T, _} <- Recs],
    Events = [E || {_, _, E} <- Recs],
    #{day => Day, seg => Seg, offset => Offset, len => Len, count => length(Recs),
      first_seq => lists:min(Seqs), last_seq => lists:max(Seqs),
      min_time => lists:min(Times), max_time => lists:max(Times),
      components => distinct([evstore_terms:component(E) || E <- Events]),
      classes => distinct([evstore_terms:class(E) || E <- Events]),
      severities => distinct([evstore_terms:severity(E) || E <- Events]),
      bloom => evstore_bloom:build(lists:append([safe_terms(E) || E <- Events]))}.

%% A block just sealed (its frame is already in blocks.idx).
-spec add(entry()) -> ok.
add(Entry) -> gen_server:call(?MODULE, {add, Entry}).

%% A day's entries, oldest first; loads the day if it is not in memory.
-spec entries(binary()) -> [entry()].
entries(Day) ->
    case gen_server:call(?MODULE, {touch, Day}, 60_000) of
        ok -> [E || {_, E} <- ets:match_object(?TAB, {{Day, '_'}, '_'})];
        {error, _} -> []
    end.

%% The writer's current day: it and the day before are kept by preference.
-spec pin(binary()) -> ok.
pin(Day) -> gen_server:call(?MODULE, {pin, Day}).

%% A day deleted (retention): its entries leave memory.
-spec forget(binary()) -> ok.
forget(Day) -> gen_server:call(?MODULE, {forget, Day}).

%% Every day with stored events, oldest first.
-spec days() -> [binary()].
days() -> gen_server:call(?MODULE, days).

%% Days in memory and their approximate size (for status and tests).
-spec loaded() -> #{binary() => non_neg_integer()}.
loaded() -> gen_server:call(?MODULE, loaded).

-spec idx_path(file:filename(), binary()) -> file:filename().
idx_path(Dir, Day) -> filename:join([Dir, Day, "blocks.idx"]).

%% -- gen_server -------------------------------------------------------------------

init(Dir) ->
    ets:new(?TAB, [ordered_set, named_table, protected, {read_concurrency, true}]),
    {ok, #{dir => Dir, cached => #{}, pinned => [], tick => 0,
           budget => application:get_env(evstore, index_cache_bytes, ?DEFAULT_BUDGET)}}.

handle_call({add, #{day := Day, first_seq := F} = E}, _From, #{cached := C} = S) ->
    case maps:is_key(Day, C) of
        true ->
            ets:insert(?TAB, {{Day, F}, E}),
            {reply, ok, evict(account(Day, entry_bytes(E), S), [])};
        false ->
            %% the day is not in memory (evicted): its entry is in blocks.idx
            %% already, and the whole day loads on its next use
            {reply, ok, S}
    end;
handle_call({touch, Day}, _From, #{cached := C} = S) ->
    case maps:is_key(Day, C) of
        true -> {reply, ok, bump(Day, S)};
        false ->
            case load(Day, S) of
                {ok, S1} -> {reply, ok, evict(S1, [Day])};
                {error, _} = E -> {reply, E, S}
            end
    end;
handle_call({pin, Day}, _From, S) ->
    Pinned = [Day, previous_day(Day)],
    S1 = lists:foldl(fun(D, Acc) ->
             case maps:is_key(D, maps:get(cached, Acc)) of
                 true -> Acc;
                 false -> case load(D, Acc) of {ok, A} -> A; _ -> Acc end
             end
         end, S#{pinned := Pinned}, Pinned),
    {reply, ok, evict(S1, [])};
handle_call({forget, Day}, _From, #{cached := C} = S) ->
    ets:match_delete(?TAB, {{Day, '_'}, '_'}),
    {reply, ok, S#{cached := maps:remove(Day, C)}};
handle_call(days, _From, #{dir := Dir} = S) ->
    Days = case file:list_dir(Dir) of
        {ok, Names} -> lists:sort([list_to_binary(N) || N <- Names, is_day(N)]);
        _ -> []
    end,
    {reply, Days, S};
handle_call(loaded, _From, #{cached := C} = S) ->
    {reply, maps:map(fun(_, {Bytes, _}) -> Bytes end, C), S};
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_request}, S}.

handle_cast(_Msg, S) -> {noreply, S}.
handle_info(_Msg, S) -> {noreply, S}.
terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% -- Internal -----------------------------------------------------------------

load(Day, #{dir := Dir} = S) ->
    case evstore_seg:scan_file(idx_path(Dir, Day)) of
        {ok, Frames, _Valid} ->
            Entries = [E || {_, _, #{day := D} = E} <- Frames, D =:= Day],
            ets:insert(?TAB, [{{Day, F}, E} || #{first_seq := F} = E <- Entries]),
            Bytes = lists:sum([entry_bytes(E) || E <- Entries]),
            {ok, account(Day, Bytes, S)};
        {error, _} = E ->
            logger:warning("[evstore_index] cannot read the index of ~s: ~0p", [Day, E]),
            E
    end.

account(Day, Bytes, #{cached := C, tick := T} = S) ->
    Old = case maps:find(Day, C) of {ok, {B, _}} -> B; error -> 0 end,
    S#{cached := C#{Day => {Old + Bytes, T + 1}}, tick := T + 1}.

bump(Day, #{cached := C, tick := T} = S) ->
    {B, _} = maps:get(Day, C),
    S#{cached := C#{Day := {B, T + 1}}, tick := T + 1}.

%% Drop days until within the budget: unpinned ones first, least recently
%% used first, then pinned ones; never the one just asked for (Keep).
evict(#{cached := C, pinned := P, budget := Budget} = S, Keep) ->
    Total = lists:sum([B || {B, _} <- maps:values(C)]),
    ByUse = lists:keysort(2, [{D, Used} || {D, {_, Used}} <- maps:to_list(C), not lists:member(D, Keep)]),
    {Pinned, Unpinned} = lists:partition(fun({D, _}) -> lists:member(D, P) end, ByUse),
    Candidates = Unpinned ++ Pinned,
    evict(Candidates, Total, Budget, S).

evict(_, Total, Budget, S) when Total =< Budget -> S;
evict([], _, _, S) -> S;
evict([{Day, _} | Rest], Total, Budget, #{cached := C} = S) ->
    {Bytes, _} = maps:get(Day, C),
    ets:match_delete(?TAB, {{Day, '_'}, '_'}),
    evict(Rest, Total - Bytes, Budget, S#{cached := maps:remove(Day, C)}).

entry_bytes(#{bloom := B}) -> evstore_bloom:size_bytes(B) + 256.

%% An event whose terms cannot be read is still stored; it is only not
%% findable by term (counted, logged once per block at most).
safe_terms(E) ->
    try evstore_terms:terms(E)
    catch C:R ->
        logger:warning("[evstore_index] terms of an event could not be read: ~0p:~0p", [C, R]),
        []
    end.

distinct(L) -> lists:usort([V || V <- L, V =/= null]).

is_day(Name) ->
    re:run(Name, "^\\d{4}-\\d{2}-\\d{2}$", [{capture, none}]) =:= match.

previous_day(Day) ->
    [Y, M, D] = [binary_to_integer(X) || X <- binary:split(Day, <<"-">>, [global])],
    Prev = calendar:gregorian_days_to_date(calendar:date_to_gregorian_days(Y, M, D) - 1),
    day_name(Prev).

day_name({Y, M, D}) ->
    iolist_to_binary(io_lib:format("~4..0B-~2..0B-~2..0B", [Y, M, D])).
