-module(learn_archive).
-behaviour(gen_server).

%% The episodic archive: every run with an outcome (success, partial or failure), kept for
%% the agent's lifetime within a size cap. The store's traces are a rolling window of the
%% latest 2,000, for the learning cycle; this is the long record, for whoever studies an
%% instance's history, and for an episodic memory later (docs/design/fwem.md). From a
%% review of eAgent's memory (20 December 2026).
%%
%% One JSON object per line, a file per day (UTC), YYYY-MM-DD.jsonl, mode 600, in
%% AGENTLEARN_ARCHIVE_DIR, else <AGENTLEARN_DATA_DIR>/archive, else
%% <AGENTS_DATA_DIR>/learn_archive; none of them: no archive, said at start. A run stored
%% again (the deferred flow's final outcome) is a second line: list/1 keeps the latest.
%% Over AGENTLEARN_ARCHIVE_MAX_MB (1024), the oldest days are removed, never today's.
%% Lines are written in batches, at most a second late; a line cut short by a crash is
%% skipped when read.
%%
%% A line: trace_id, instance, agent_id, parent, at (ms), outcome, score, signal, steps,
%% tools, injected, cost_usd, input and output (their first 2,000 characters).

-include("learn.hrl").

-export([start_link/0, add/1, list/1, stats/0, flush/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-ifdef(TEST).
-export([line/1]).
-endif.

-define(FLUSH_MS, 1000).
-define(BATCH, 200).
-define(TEXT, 2000).
-define(DEFAULT_MAX_MB, 1024).
-define(LIST_MAX, 1000).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% A run, archived when it has an outcome; never blocks or fails the caller.
-spec add(#trace{}) -> ok.
add(#trace{outcome = undefined}) -> ok;
add(#trace{} = T) ->
    case whereis(?MODULE) of
        undefined -> ok;
        Pid -> gen_server:cast(Pid, {add, T})
    end.

%% Runs, newest first. Opts: instance, outcome (success | partial | failure, binary),
%% since and until (ms), limit (100; at most 1,000).
-spec list(map()) -> {ok, [map()]} | {error, no_archive}.
list(Opts) ->
    case dir() of
        undefined -> {error, no_archive};
        Dir ->
            _ = flush(),
            Limit = min(?LIST_MAX, max(1, maps:get(limit, Opts, 100))),
            Since = maps:get(since, Opts, 0),
            Until = maps:get(until, Opts, erlang:system_time(millisecond) + 1),
            Files = [F || F <- lists:reverse(lists:sort(filelib:wildcard(filename:join(Dir, "*.jsonl")))),
                          in_range(F, Since, Until)],
            {ok, collect(Files, Opts#{since => Since, until => Until}, Limit, #{}, [])}
    end.

-spec stats() -> map().
stats() ->
    case dir() of
        undefined -> #{archive => false};
        Dir ->
            Files = filelib:wildcard(filename:join(Dir, "*.jsonl")),
            #{archive => true, dir => unicode:characters_to_binary(Dir), days => length(Files),
              bytes => lists:sum([filelib:file_size(F) || F <- Files]), max_bytes => max_bytes()}
    end.

%% Write what is waiting (list/1 does, so it sees the latest runs).
-spec flush() -> ok.
flush() ->
    case whereis(?MODULE) of
        undefined -> ok;
        Pid -> catch gen_server:call(Pid, flush, 10000), ok
    end.

%% -- the process ------------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),
    case dir() of
        undefined ->
            logger:info("[archive] no directory (AGENTLEARN_ARCHIVE_DIR, AGENTLEARN_DATA_DIR or AGENTS_DATA_DIR): "
                        "runs are not archived"),
            {ok, #{dir => undefined, pending => []}};
        Dir ->
            case filelib:ensure_dir(filename:join(Dir, "x")) of
                ok ->
                    logger:info("[archive] runs archived in ~s (at most ~p MB)", [Dir, max_bytes() div 1048576]),
                    {ok, #{dir => Dir, pending => []}};
                {error, R} ->
                    logger:warning("[archive] ~s not usable (~p): runs are not archived", [Dir, R]),
                    {ok, #{dir => undefined, pending => []}}
            end
    end.

handle_call(flush, _From, S) -> {reply, ok, write(S)};
handle_call(_, _From, S) -> {reply, {error, unknown}, S}.

handle_cast({add, _}, #{dir := undefined} = S) -> {noreply, S};
handle_cast({add, T}, #{pending := P} = S) ->
    case try {ok, line(T)} catch C:R -> {error, {C, R}} end of
        {ok, Line} ->
            case P of [] -> erlang:send_after(?FLUSH_MS, self(), flush); _ -> ok end,
            add_line(Line, S);
        {error, Why} ->
            logger:warning("[archive] run ~s not archived: ~p", [T#trace.trace_id, Why]),
            {noreply, S}
    end;
handle_cast(_, S) -> {noreply, S}.

add_line(Line, #{pending := P} = S) ->
    S1 = S#{pending := [Line | P]},
    case length(P) + 1 >= ?BATCH of
        true -> {noreply, write(S1)};
        false -> {noreply, S1}
    end.

handle_info(flush, S) -> {noreply, write(S)};
handle_info(_, S) -> {noreply, S}.

terminate(_, S) -> _ = write(S), ok.

%% The waiting lines, each in its day's file; then the cap.
write(#{pending := []} = S) -> S;
write(#{dir := Dir, pending := P} = S) ->
    ByDay = maps:groups_from_list(fun({Day, _}) -> Day end, fun({_, L}) -> L end, lists:reverse(P)),
    maps:foreach(fun(Day, Lines) ->
                     F = filename:join(Dir, Day ++ ".jsonl"),
                     New = not filelib:is_regular(F),
                     case file:write_file(F, Lines, [append]) of
                         ok -> New andalso file:change_mode(F, 8#600);
                         {error, R} -> logger:warning("[archive] writing ~s failed: ~p (~p run(s) lost)",
                                                      [F, R, length(Lines)])
                     end
                 end, ByDay),
    cap(Dir),
    S#{pending := []}.

%% Over the cap: the oldest days go, today's stays.
cap(Dir) ->
    Files = lists:sort(filelib:wildcard(filename:join(Dir, "*.jsonl"))),
    Sizes = [{F, filelib:file_size(F)} || F <- Files],
    drop(Sizes, lists:sum([B || {_, B} <- Sizes]), max_bytes()).

drop([_], _, _) -> ok;
drop([{F, B} | Rest], Total, Max) when Total > Max ->
    _ = file:delete(F),
    logger:notice("[archive] removed ~s (the archive is over its cap)", [filename:basename(F)]),
    drop(Rest, Total - B, Max);
drop(_, _, _) -> ok.

%% -- a run as a line ---------------------------------------------------------------

line(#trace{trace_id = Id, agent_id = A, parent_trace_id = Parent, task_input = In, final_output = Out,
            outcome = #outcome{status = St, score = Sc, signal_source = Sig}, steps = Steps,
            injected_knowledge = K, environment = Env, created_at = At, cost_usd = Cost}) ->
    Tools = lists:usort([text(D, 60) || #step{step_type = tool_use, decision = D} <- Steps, is_binary(D)]),
    M = #{trace_id => Id, agent_id => A, parent => null_or(Parent), at => At,
          instance => null_or(case maps:get(profile, Env, undefined) of P when is_binary(P) -> P; _ -> undefined end),
          outcome => St, score => null_or(Sc), signal => Sig, steps => length(Steps),
          tools => lists:sublist(Tools, 20), injected => K, cost_usd => Cost,
          input => text(In, ?TEXT), output => null_or(text(Out, ?TEXT))},
    {day(At), [json:encode(M), $\n]}.

text(undefined, _) -> undefined;
text(B, N) when is_binary(B) ->
    case string:length(B) > N of
        true -> unicode:characters_to_binary(string:slice(B, 0, N));
        false -> B
    end;
text(_, _) -> undefined.

null_or(undefined) -> null;
null_or(V) -> V.

day(Ms) ->
    {{Y, Mo, D}, _} = calendar:system_time_to_universal_time(Ms, millisecond),
    lists:flatten(io_lib:format("~4..0B-~2..0B-~2..0B", [Y, Mo, D])).

%% -- reading -----------------------------------------------------------------------

in_range(F, Since, Until) ->
    Day = filename:basename(F, ".jsonl"),
    Day >= day(Since) andalso Day =< day(Until).

collect([], _, _, _, Acc) -> lists:reverse(Acc);
collect(_, _, Limit, _, Acc) when length(Acc) >= Limit -> lists:reverse(Acc);
collect([F | Fs], Opts, Limit, Seen, Acc) ->
    Lines = case file:read_file(F) of
                {ok, B} -> lists:reverse(binary:split(B, <<"\n">>, [global, trim_all]));
                _ -> []
            end,
    {Seen1, Acc1} = lists:foldl(fun(L, {Sn, A}) ->
                                    case length(A) >= Limit of
                                        true -> {Sn, A};
                                        false -> take(L, Opts, Sn, A)
                                    end
                                end, {Seen, Acc}, Lines),
    collect(Fs, Opts, Limit, Seen1, Acc1).

%% Newest first within a file (a run's later line, its final outcome, comes first and wins).
take(L, Opts, Seen, Acc) ->
    try json:decode(L) of
        #{<<"trace_id">> := Id, <<"at">> := At} = R when not is_map_key(Id, Seen) ->
            Seen1 = Seen#{Id => true},
            case wanted(R, At, Opts) of
                true -> {Seen1, [R | Acc]};
                false -> {Seen1, Acc}
            end;
        _ -> {Seen, Acc}
    catch _:_ -> {Seen, Acc}                   %% a line cut short
    end.

wanted(R, At, #{since := Since, until := Until} = Opts) ->
    At >= Since andalso At < Until
        andalso match(maps:get(instance, Opts, undefined), maps:get(<<"instance">>, R, null))
        andalso match(maps:get(outcome, Opts, undefined), maps:get(<<"outcome">>, R, null)).

match(undefined, _) -> true;
match(V, V) -> true;
match(V, B) when is_atom(V) -> atom_to_binary(V) =:= B;
match(_, _) -> false.

%% -- settings ----------------------------------------------------------------------

dir() ->
    case {env("AGENTLEARN_ARCHIVE_DIR"), env("AGENTLEARN_DATA_DIR"), application:get_env(learn, data_dir),
          env("AGENTS_DATA_DIR")} of
        {D, _, _, _} when D =/= undefined -> D;
        {_, D, _, _} when D =/= undefined -> filename:join(D, "archive");
        {_, _, {ok, D}, _} when is_list(D); is_binary(D) -> filename:join(D, "archive");
        {_, _, _, D} when D =/= undefined -> filename:join(D, "learn_archive");
        _ -> undefined
    end.

env(V) ->
    case os:getenv(V) of
        S when is_list(S), S =/= "" -> S;
        _ -> undefined
    end.

max_bytes() ->
    case env("AGENTLEARN_ARCHIVE_MAX_MB") of
        undefined -> ?DEFAULT_MAX_MB * 1048576;
        S -> try list_to_integer(S) * 1048576 catch _:_ -> ?DEFAULT_MAX_MB * 1048576 end
    end.
