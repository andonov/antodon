%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% respond_guard_test.erl — the hourly count of automatic actions survives a
%% restart: the limit holds across deploys; times older than an hour, and a
%% damaged file, are dropped.
-module(respond_guard_test).
-include_lib("eunit/include/eunit.hrl").

start(Dir) ->
    case whereis(respond_guard) of undefined -> ok; Old -> gen_server:stop(Old) end,
    {ok, P} = respond_guard:start_link(#{dir => Dir, max_automatic_per_hour => 3}), unlink(P),
    P.

survives_restart_test() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/guard_restart"),
    _ = file:del_dir_r(Dir),
    ok = filelib:ensure_path(Dir),
    try
        start(Dir),
        ok = respond_guard:claim(<<"ssh">>),
        ok = respond_guard:claim(<<"firewall">>),
        #{automatic_last_hour := 2} = respond_guard:status(),
        %% a restart (a deploy): still two this hour
        start(Dir),
        #{automatic_last_hour := 2, paused := false} = respond_guard:status(),
        ok = respond_guard:claim(<<"ssh">>),
        %% the limit (3) holds across the restart: the fourth pauses automation
        {no, <<"automation is paused", _/binary>>} = respond_guard:claim(<<"ssh">>),
        start(Dir),
        #{paused := true, automatic_last_hour := 3} = respond_guard:status(),
        {ok, #{paused := false, automatic_last_hour := 0}} = respond_guard:resume(<<"test">>),
        start(Dir),
        #{automatic_last_hour := 0} = respond_guard:status(),
        %% times older than an hour (or not times at all) are dropped when read
        File = filename:join(Dir, "respond_guard.term"),
        Now = erlang:system_time(millisecond),
        ok = file:write_file(File, io_lib:format("~0p.~n", [#{kill_switch => false, paused => false,
                                                              times => [Now - 7_200_000, Now - 60_000, junk, Now + 9_999_999]}])),
        start(Dir),
        #{automatic_last_hour := 1} = respond_guard:status(),
        %% a damaged file: a fresh start, not a crash
        ok = file:write_file(File, <<"not erlang terms">>),
        start(Dir),
        #{automatic_last_hour := 0, kill_switch := false} = respond_guard:status()
    after
        catch gen_server:stop(respond_guard),
        file:del_dir_r(Dir)
    end.

%% Short (flood) blocks have their own budget: past it they wait, automation
%% does not pause, and the main budget is untouched.
volume_budget_test() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/guard_volume"),
    _ = file:del_dir_r(Dir),
    ok = filelib:ensure_path(Dir),
    case whereis(respond_guard) of undefined -> ok; Old -> gen_server:stop(Old) end,
    {ok, P} = respond_guard:start_link(#{dir => Dir, max_automatic_per_hour => 3, max_volume_per_hour => 3}), unlink(P),
    try
        [ok = respond_guard:claim(<<"firewall">>, volume) || _ <- [1, 2, 3]],
        {no, <<"more than 3 short (flood) blocks", _/binary>>} = respond_guard:claim(<<"firewall">>, volume),
        #{paused := false, automatic_last_hour := 0, short_blocks_last_hour := 3} = respond_guard:status(),
        %% brute force and scans still answered
        ok = respond_guard:claim(<<"ssh">>),
        ok = respond_guard:claim(<<"ssh">>, normal)
    after
        catch gen_server:stop(respond_guard),
        file:del_dir_r(Dir)
    end.

%% A hold: one component's automatic actions wait, the others run; the whole
%% host ("*"); kept across a restart; released.
hold_test() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/guard_hold"),
    _ = file:del_dir_r(Dir),
    ok = filelib:ensure_path(Dir),
    Start = fun() ->
                case whereis(respond_guard) of undefined -> ok; Old -> gen_server:stop(Old) end,
                {ok, P} = respond_guard:start_link(#{dir => Dir, max_automatic_per_hour => 100}), unlink(P)
            end,
    Start(),
    try
        {ok, #{holds := [#{instance := <<"ssh">>, reason := <<"incident 42">>}]}} =
            respond_guard:hold(<<"ssh">>, <<"Anto">>, <<"incident 42">>),
        {no, <<"held: incident 42; automatic actions wait for the owner">>} = respond_guard:claim(<<"ssh">>),
        {no, <<"held", _/binary>>} = respond_guard:claim(<<"ssh">>, volume),
        ok = respond_guard:claim(<<"firewall">>),
        %% kept across a restart
        Start(),
        {no, _} = respond_guard:claim(<<"ssh">>),
        %% the whole host
        {ok, _} = respond_guard:hold(<<"*">>, <<"fleet">>, null),
        {no, <<"held (the whole host); automatic actions wait for the owner">>} = respond_guard:claim(<<"firewall">>),
        {ok, _} = respond_guard:release(<<"*">>, <<"Anto">>),
        {ok, #{holds := []}} = respond_guard:release(<<"ssh">>, <<"Anto">>),
        {error, not_held} = respond_guard:release(<<"ssh">>, <<"Anto">>),
        ok = respond_guard:claim(<<"ssh">>)
    after
        catch gen_server:stop(respond_guard),
        file:del_dir_r(Dir)
    end.
