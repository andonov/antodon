%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% evstore_retention.erl — keeps the event store within its limits (spec
%% §10.2 Retention, NFR-07): at most retention_days days (default 30) and
%% max_bytes on disk (default 5 GB, segments and index together), whichever
%% comes first. Whole day directories go, oldest first; the day being
%% written never does.
%%
%% Effective retention is reported (status/0). When the size cap cuts it
%% below min_days (default 7), retention is "short": logged, and flagged in
%% the status for the self-guard agent to raise as a finding (FR-SP-07).
%% Checked at start and every check_ms (default 1 h); run/0 checks now.
-module(evstore_retention).
-behaviour(gen_server).

-export([start_link/1, run/0, status/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(DAY_MS, 86_400_000).

start_link(Dir) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Dir, []).

-spec run() -> map().
run() -> gen_server:call(?MODULE, run, 120_000).

-spec status() -> map().
status() -> gen_server:call(?MODULE, status).

init(Dir) ->
    self() ! check,
    {ok, #{dir => Dir, last => #{}}}.

handle_call(run, _From, S) ->
    R = check(S),
    {reply, R, S#{last := R}};
handle_call(status, _From, #{last := L} = S) ->
    {reply, L, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info(check, S) ->
    R = check(S),
    erlang:send_after(env(check_ms, 3_600_000), self(), check),
    {noreply, S#{last := R}};
handle_info(_Msg, S) ->
    {noreply, S}.

terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% -- The check ----------------------------------------------------------------

check(#{dir := undefined}) ->
    #{enabled => false};
check(#{dir := Dir}) ->
    MaxDays = env(retention_days, 30),
    MaxBytes = env(max_bytes, 5 * 1024 * 1024 * 1024),
    MinDays = env(min_days, 7),
    Today = evstore_writer:today(),
    Oldest = evstore_writer:day_of(evstore_writer:now_ms() - (MaxDays - 1) * ?DAY_MS),
    Days = [{D, dir_bytes(filename:join(Dir, D))} || D <- days(Dir)],
    %% too old first, then oldest-first while over the size cap
    {Aged, Young} = lists:partition(fun({D, _}) -> D < Oldest andalso D =/= Today end, Days),
    {BySize, Kept} = over_cap(Young, MaxBytes, Today),
    Deleted = [delete_day(Dir, D, Reason) || {Reason, {D, _}} <- [{age, X} || X <- Aged] ++ [{size, X} || X <- BySize]],
    KeptDays = [D || {D, _} <- Kept],
    Effective = case KeptDays of
        [] -> 0;
        [First | _] -> days_between(First, Today) + 1
    end,
    Short = BySize =/= [] andalso Effective < MinDays,
    Short andalso logger:warning("[evstore] retention is ~b day(s), below the ~b-day minimum: "
                                 "events arrive faster than max_bytes (~b) allows", [Effective, MinDays, MaxBytes]),
    #{enabled => true, days_kept => length(KeptDays), effective_days => Effective,
      bytes => lists:sum([B || {_, B} <- Kept]), max_bytes => MaxBytes, retention_days => MaxDays,
      min_days => MinDays, short => Short, deleted => Deleted,
      oldest_day => case KeptDays of [] -> null; [O | _] -> O end}.

%% Days (oldest first) to delete so the rest fits MaxBytes; never Today.
over_cap(Days, MaxBytes, Today) ->
    Total = lists:sum([B || {_, B} <- Days]),
    over_cap(Days, Total, MaxBytes, Today, []).

over_cap([{D, B} | Rest], Total, Max, Today, Del) when Total > Max, D =/= Today ->
    over_cap(Rest, Total - B, Max, Today, [{D, B} | Del]);
over_cap(Kept, _Total, _Max, _Today, Del) ->
    {lists:reverse(Del), Kept}.

delete_day(Dir, Day, Reason) ->
    ok = evstore_index:forget(Day),
    case file:del_dir_r(filename:join(Dir, Day)) of
        ok -> logger:notice("[evstore] deleted the events of ~s (~p)", [Day, Reason]);
        {error, Why} -> logger:warning("[evstore] could not delete ~s: ~0p", [Day, Why])
    end,
    #{day => Day, reason => Reason}.

dir_bytes(D) ->
    case file:list_dir(D) of
        {ok, Names} -> lists:sum([filelib:file_size(filename:join(D, N)) || N <- Names]);
        _ -> 0
    end.

days(Dir) ->
    case file:list_dir(Dir) of
        {ok, Names} ->
            lists:sort([list_to_binary(N) || N <- Names,
                                             re:run(N, "^\\d{4}-\\d{2}-\\d{2}$", [{capture, none}]) =:= match]);
        _ -> []
    end.

days_between(A, B) ->
    G = fun(D) ->
            [Y, M, Dd] = [binary_to_integer(X) || X <- binary:split(D, <<"-">>, [global])],
            calendar:date_to_gregorian_days(Y, M, Dd)
        end,
    G(B) - G(A).

env(K, D) -> application:get_env(evstore, K, D).
