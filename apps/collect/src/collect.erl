%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% collect.erl — the collectors' health (spec FR-TC-06, FR-TC-07): for each
%% enabled source, ok, degraded (records dropped in the last 10 minutes:
%% over budget, or the sink refused them) or down (journalctl not running
%% for a minute or reporting an error; a poller without a successful poll
%% in three intervals). A source that goes down may mean tampering: the
%% self-guard agent raises it as a finding.
-module(collect).

-export([health/0, health/1]).

-define(DROP_WINDOW_MS, 600_000).
-define(DOWN_AFTER_MS, 60_000).

-spec health() -> #{atom() => map()}.
health() -> health(erlang:system_time(millisecond)).

-spec health(integer()) -> #{atom() => map()}.
health(Now) ->
    Sources = application:get_env(collect, sources, [journald, proc, sockets, packages, nginx]),
    maps:from_list([{Src, source(Src, Now)} || Src <- Sources]).

source(Src, Now) ->
    M = module(Src),
    case whereis(M) =/= undefined andalso catch M:status() of
        false -> #{state => down, reason => <<"not running">>};
        #{} = St -> judge(Src, St, Now);
        Other -> #{state => down, reason => iolist_to_binary(io_lib:format("~0p", [Other]))}
    end.

judge(journald, #{error := E}, _Now) when E =/= null ->
    #{state => down, reason => E};
judge(journald, #{running := false, down_since := Since}, Now) when is_integer(Since), Now - Since >= ?DOWN_AFTER_MS ->
    #{state => down, reason => <<"journalctl is not running">>, since => Since};
judge(journald, St, Now) ->
    drops(St, Now);
judge(_Poller, #{last_ok := null}, _Now) ->
    #{state => down, reason => <<"no successful poll yet">>};
judge(_Poller, #{last_ok := Ok, poll_ms := Ms} = St, Now) when Now - Ok > 3 * Ms ->
    #{state => down, reason => <<"no successful poll in three intervals">>, since => Ok + Ms, last_ok => maps:get(last_ok, St)};
judge(_Poller, St, Now) ->
    drops(St, Now).

drops(#{last_drop := D}, Now) when is_integer(D), Now - D < ?DROP_WINDOW_MS ->
    #{state => degraded, reason => <<"records dropped in the last 10 minutes">>, last_drop => D};
drops(_St, _Now) ->
    #{state => ok}.

module(journald) -> collect_journald;
module(proc) -> collect_proc;
module(sockets) -> collect_sockets;
module(packages) -> collect_packages;
module(nginx) -> collect_nginx.
