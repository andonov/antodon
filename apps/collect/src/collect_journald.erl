%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% collect_journald.erl — reads the journal (spec FR-TC-01) and hands
%% parsed records to a sink in batches.
%%
%% It runs `journalctl -o json --follow` as a port, limited to the fields
%% and identifiers it needs (collect_auth:identifiers/0). Where it starts:
%% after the cursor it saved last (no gap after a restart), else at the end
%% of the journal (only new entries; app env backfill, e.g. "-1h", reads
%% back further). Catching up (from a saved cursor, or a backfill) reads the
%% backlog in chunks of catchup_lines (5000): `journalctl ... | head -n N`
%% without --follow, each chunk delivered and its cursor saved before the next
%% one starts. The sink paces the reading, nothing of the backlog is dropped,
%% and the collector never holds more than one chunk: a port has no flow
%% control, and a --follow over days of journal put all of it in the mailbox
%% at once (on a production server, 2026-12: 5 days, the node starved of memory). A chunk
%% shorter than N means the backlog is read: it follows from there, under the
%% rate budget. Delivery is at least once: a crash between handing a
%% batch over and saving its cursor replays that batch, and each record
%% carries its journal cursor so later stages can drop the repeat.
%%
%% A record: #{source => journald, time (ms), host, ident, pid, unit,
%% cursor, message, type, outcome, fields} (type, outcome and fields from
%% collect_auth:parse/2; unknown messages are delivered too, type unknown).
%%
%% Settings (collect app env): journalctl (path; default found on PATH),
%% identifiers, backfill (undefined), batch_ms (200), batch_max (500),
%% max_pending (50000), max_rate (2000 lines/s) and burst (20000): lines past
%% the budget are dropped and counted (FR-TC-06; live lines only, not a catch-up),
%% catchup_lines (5000), sink ({collect_ingest, deliver}: OCSF into the event
%% store), cursor_save_ms (200, at most one cursor write per interval); the cursor lives in
%% ANTODON_COLLECT_DIR (antodon-env.sh: <data>/collect), else app env
%% state_dir, else nowhere (tests).
-module(collect_journald).
-behaviour(gen_server).

-export([start_link/0, start_link/1, status/0, record/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(FIELDS, "MESSAGE,SYSLOG_IDENTIFIER,SYSLOG_PID,_PID,_HOSTNAME,_SYSTEMD_UNIT,PRIORITY").
-define(MAX_BACKOFF_MS, 60_000).

start_link() -> start_link(#{}).

start_link(Opts) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

-spec status() -> map().
status() -> gen_server:call(?MODULE, status).

%% -- gen_server -------------------------------------------------------------------

init(Opts) ->
    process_flag(trap_exit, true),
    Get = fun(K, D) -> maps:get(K, Opts, application:get_env(collect, K, D)) end,
    CursorFile = case Get(state_dir, state_dir()) of
        undefined -> undefined;
        Dir -> ok = filelib:ensure_path(Dir), filename:join(Dir, "journald.cursor")
    end,
    S = #{journalctl => Get(journalctl, os:find_executable("journalctl")),
          identifiers => Get(identifiers, collect_auth:identifiers()),
          backfill => Get(backfill, undefined),
          catchup_lines => Get(catchup_lines, 5000), sh => os:find_executable("sh"), chunk_n => 0,
          batch_ms => Get(batch_ms, 200), batch_max => Get(batch_max, 500),
          max_pending => Get(max_pending, 50_000),
          sink => Get(sink, {collect_ingest, deliver}),
          cursor_save_ms => Get(cursor_save_ms, 200),
          cursor_file => CursorFile, cursor => read_cursor(CursorFile), saved_cursor => undefined,
          mode => follow,
          saved_at => 0, port => undefined, partial => [], pending => [], pending_n => 0,
          timer => undefined, backoff => 1000, error => null,
          rate => Get(max_rate, 2000), burst => Get(burst, 20_000),
          tokens => float(Get(burst, 20_000)), refilled => erlang:monotonic_time(millisecond),
          down_since => erlang:system_time(millisecond), last_drop => null,
          counts => #{lines => 0, records => 0, unknown => 0, delivered => 0, dropped => 0,
                      over_budget => 0, not_json => 0, restarts => 0, chunks => 0}},
    %% a saved cursor or a backfill: the backlog first, in chunks
    Mode = case {maps:get(cursor, S), maps:get(backfill, S)} of
        {undefined, undefined} -> follow;
        _ -> catchup
    end,
    {ok, open(S#{mode := Mode})}.

handle_call(status, _From, S) ->
    #{counts := C, cursor := Cur, port := P, error := E, pending_n := N, down_since := Down, last_drop := Drop,
      mode := Mode} = S,
    {reply, C#{running => P =/= undefined, cursor => null_if(Cur), pending => N, error => E,
               down_since => Down, last_drop => Drop, mode => Mode}, S};
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_request}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info({Port, {data, {noeol, Part}}}, #{port := Port, partial := P} = S) ->
    {noreply, S#{partial := [Part | P]}};
handle_info({Port, {data, {eol, Tail}}}, #{port := Port, partial := P} = S) ->
    Line = iolist_to_binary(lists:reverse([Tail | P])),
    {noreply, maybe_deliver(line(Line, S#{partial := []}))};
handle_info({Port, {exit_status, 0}}, #{port := Port, mode := catchup} = S) ->
    {noreply, chunk_done(S)};
handle_info({Port, {exit_status, Status}}, #{port := Port} = S) ->
    {noreply, exited(Status, S)};
handle_info({'EXIT', Port, Why}, #{port := Port} = S) ->
    {noreply, exited(Why, S)};
handle_info(deliver, S) ->
    {noreply, deliver(S#{timer := undefined})};
handle_info(reopen, S) ->
    {noreply, open(S)};
handle_info(_Msg, S) ->
    {noreply, S}.

terminate(_Reason, #{port := Port} = S) ->
    S1 = deliver(S),
    save_cursor(S1#{saved_at := force}),
    case Port of
        undefined -> ok;
        _ -> catch port_close(Port)
    end,
    ok.

code_change(_Old, S, _Extra) -> {ok, S}.

%% -- The port -----------------------------------------------------------------

open(#{journalctl := false} = S) ->
    logger:warning("[collect_journald] journalctl not found: the journal is not read"),
    S#{error := <<"journalctl not found">>};
open(#{mode := catchup, sh := false} = S) ->
    %% no shell for the chunks: the backlog through --follow, as before
    open(S#{mode := follow});
open(#{journalctl := Exe, identifiers := Ids, cursor := Cursor, backfill := Back, mode := Mode,
       sh := Sh, catchup_lines := N} = S) ->
    Start = case {Cursor, Back} of
        {undefined, undefined} -> ["--lines=0"];
        {undefined, Since} -> ["--since=" ++ to_list(Since)];
        {C, _} -> ["--after-cursor=" ++ binary_to_list(C)]
    end,
    Args = ["-o", "json", "--no-pager", "--output-fields=" ++ ?FIELDS]
           ++ Start ++ lists:append([["-t", binary_to_list(I)] || I <- Ids]),
    %% a chunk: the shell runs journalctl with these arguments as they are
    %% ("$0" "$@", nothing interpolated) and head ends it after N lines
    {Prog, PArgs} = case Mode of
        follow -> {Exe, ["--follow" | Args]};
        catchup -> {Sh, ["-c", "\"$0\" \"$@\" | head -n " ++ integer_to_list(N), Exe | Args]}
    end,
    try
        Port = open_port({spawn_executable, Prog},
                         [{args, PArgs}, {line, 65536}, binary, exit_status, use_stdio, stderr_to_stdout]),
        S#{port := Port, partial := [], error := null, down_since := null, chunk_n := 0}
    catch error:Why ->
        logger:warning("[collect_journald] cannot start journalctl: ~0p", [Why]),
        retry(S#{error := fmt(Why)})
    end.

%% A chunk of the backlog is read: delivered and its cursor saved before the
%% next one; a short chunk means the backlog is done, and it follows.
chunk_done(#{catchup_lines := N, chunk_n := Got, counts := C} = S) ->
    case deliver(S#{port := undefined}) of
        #{pending_n := 0} = S1 ->
            S2 = save_cursor(S1#{saved_at := force}),
            Next = case Got < N of true -> follow; false -> catchup end,
            _ = Next =:= follow andalso
                logger:notice("[collect_journald] the backlog is read (~b chunks): following", [maps:get(chunks, C) + 1]),
            open(S2#{mode := Next, counts := (maps:get(counts, S2))#{chunks := maps:get(chunks, C) + 1}});
        S1 ->
            %% the sink refused it: the same chunk again later, from the cursor
            retry(S1#{pending := [], pending_n := 0})
    end.

%% journalctl stopped: what was not delivered is read again from the cursor.
exited(Why, S) ->
    logger:warning("[collect_journald] journalctl exited (~0p); restarting from the last delivered entry", [Why]),
    #{counts := C} = S1 = deliver(S),
    retry(S1#{port := undefined, partial := [], down_since := erlang:system_time(millisecond),
              counts := C#{restarts := maps:get(restarts, C) + 1}}).

retry(#{backoff := B} = S) ->
    erlang:send_after(B, self(), reopen),
    S#{backoff := min(B * 2, ?MAX_BACKOFF_MS)}.

%% -- Lines → records ----------------------------------------------------------

line(<<"{", _/binary>> = Line, #{mode := catchup, chunk_n := K} = S) ->
    %% the backlog: paced by the sink, never dropped
    entry(Line, S#{chunk_n := K + 1});
line(<<"{", _/binary>> = Line, S0) ->
    case take_token(S0) of
        {ok, S} -> entry(Line, S);
        {over, #{counts := C} = S} ->
            S#{counts := C#{lines := maps:get(lines, C) + 1, over_budget := maps:get(over_budget, C) + 1},
               last_drop := erlang:system_time(millisecond)}
    end;
line(Line, #{counts := C} = S) ->
    %% journalctl's own words (stderr): permissions, a missing journal
    logger:warning("[collect_journald] journalctl: ~ts", [Line]),
    S#{counts := C#{not_json := maps:get(not_json, C) + 1}, error := Line}.

%% The rate budget: a token bucket of burst lines, refilled at rate per second.
take_token(#{rate := Rate, burst := Burst, tokens := T0, refilled := At} = S) ->
    Now = erlang:monotonic_time(millisecond),
    T = min(float(Burst), T0 + (Now - At) * Rate / 1000),
    case T >= 1.0 of
        true -> {ok, S#{tokens := T - 1.0, refilled := Now}};
        false -> {over, S#{tokens := T, refilled := Now}}
    end.

entry(Line, #{counts := C} = S) ->
    C1 = C#{lines := maps:get(lines, C) + 1},
    try json:decode(Line) of
        Entry when is_map(Entry) ->
            R = record(Entry),
            Unknown = maps:get(type, R) =:= unknown,
            add(R, S#{counts := C1#{records := maps:get(records, C1) + 1,
                                    unknown := maps:get(unknown, C1) + (case Unknown of true -> 1; false -> 0 end)},
                      backoff := 1000});
        _ -> S#{counts := C1#{not_json := maps:get(not_json, C1) + 1}}
    catch _:_ ->
        S#{counts := C1#{not_json := maps:get(not_json, C1) + 1}}
    end.

%% A journal entry (journalctl -o json) as a record.
-spec record(map()) -> map().
record(E) ->
    Ident = text(maps:get(<<"SYSLOG_IDENTIFIER">>, E, <<>>)),
    Msg = text(maps:get(<<"MESSAGE">>, E, <<>>)),
    {Type, Outcome, Fields} = collect_auth:parse(Ident, Msg),
    #{source => journald,
      time => case catch binary_to_integer(maps:get(<<"__REALTIME_TIMESTAMP">>, E, <<>>)) of
                  Us when is_integer(Us) -> Us div 1000;
                  _ -> os:system_time(millisecond)
              end,
      host => text(maps:get(<<"_HOSTNAME">>, E, <<>>)),
      ident => Ident,
      pid => int(maps:get(<<"SYSLOG_PID">>, E, maps:get(<<"_PID">>, E, null))),
      unit => case maps:get(<<"_SYSTEMD_UNIT">>, E, null) of null -> null; U -> text(U) end,
      cursor => maps:get(<<"__CURSOR">>, E, null),
      message => Msg,
      type => Type, outcome => Outcome, fields => Fields}.

%% -- Batching and delivery --------------------------------------------------

add(R, #{pending := P, pending_n := N, max_pending := Max, counts := C} = S) when N >= Max ->
    %% the sink is not keeping up: drop the oldest, count it (FR-TC-06)
    Kept = lists:droplast(P),
    S#{pending := [R | Kept], counts := C#{dropped := maps:get(dropped, C) + 1},
       last_drop := erlang:system_time(millisecond)};
add(R, #{pending := P, pending_n := N} = S) ->
    S#{pending := [R | P], pending_n := N + 1}.

maybe_deliver(#{pending_n := N, batch_max := Max} = S) when N >= Max -> deliver(S);
maybe_deliver(#{pending_n := 0} = S) -> S;
maybe_deliver(#{timer := undefined, batch_ms := Ms} = S) ->
    S#{timer := erlang:send_after(Ms, self(), deliver)};
maybe_deliver(S) -> S.

deliver(#{pending_n := 0} = S) -> S;
deliver(#{pending := P, sink := {M, F}, counts := C} = S) ->
    Batch = lists:reverse(P),
    case catch M:F(Batch) of
        ok ->
            Last = lists:last(Batch),
            S1 = S#{pending := [], pending_n := 0, cursor := maps:get(cursor, Last),
                    counts := C#{delivered := maps:get(delivered, C) + length(Batch)}},
            save_cursor(S1);
        Other ->
            %% kept and retried; past max_pending the oldest go (add/2)
            logger:warning("[collect_journald] the sink refused a batch of ~b: ~0p", [length(Batch), Other]),
            case S of
                #{timer := undefined, batch_ms := Ms} -> S#{timer := erlang:send_after(Ms * 5, self(), deliver)};
                _ -> S
            end
    end.

%% -- Cursor -------------------------------------------------------------------

state_dir() ->
    case os:getenv("ANTODON_COLLECT_DIR") of
        D when is_list(D), D =/= "" -> D;
        _ -> undefined
    end.

read_cursor(undefined) -> undefined;
read_cursor(File) ->
    case file:read_file(File) of
        {ok, B} -> case string:trim(B) of <<>> -> undefined; C -> C end;
        _ -> undefined
    end.

%% At most once per cursor_save_ms (and at stop): a temp file, synced,
%% renamed. The shorter the interval, the fewer records a crash replays.
save_cursor(#{cursor_file := undefined} = S) -> S;
save_cursor(#{cursor := undefined} = S) -> S;
save_cursor(#{cursor := C, saved_cursor := C} = S) -> S;
save_cursor(#{cursor_file := File, cursor := C, saved_at := At, cursor_save_ms := Every} = S) ->
    Now = erlang:monotonic_time(millisecond),
    case At =:= force orelse Now - At >= Every of
        true ->
            Tmp = File ++ ".tmp",
            case file:write_file(Tmp, C, [sync]) of
                ok -> ok = file:rename(Tmp, File), S#{saved_cursor := C, saved_at := Now};
                {error, Why} ->
                    logger:warning("[collect_journald] cannot save the cursor: ~0p", [Why]),
                    S
            end;
        false -> S
    end.

%% -- Helpers ------------------------------------------------------------------

%% MESSAGE comes as a list of bytes when it is not valid UTF-8.
text(B) when is_binary(B) -> B;
text(L) when is_list(L) -> try list_to_binary(L) catch _:_ -> <<>> end;
text(_) -> <<>>.

int(null) -> null;
int(B) when is_binary(B) -> try binary_to_integer(B) catch _:_ -> null end;
int(_) -> null.

null_if(undefined) -> null;
null_if(V) -> V.

to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) when is_list(L) -> L.

fmt(T) -> iolist_to_binary(io_lib:format("~0p", [T])).
