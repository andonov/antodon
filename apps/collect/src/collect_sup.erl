%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% collect_sup.erl — the sink, then the collectors the app env enables
%% (sources, default [journald, proc, sockets, packages]).
-module(collect_sup).
-behaviour(supervisor).

-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    Sources = application:get_env(collect, sources, [journald, proc, sockets, packages, nginx]),
    Collectors = [#{id => M, start => {M, start_link, []}, restart => permanent, shutdown => 10000, type => worker}
                  || {Src, M} <- [{journald, collect_journald}, {proc, collect_proc},
                                  {sockets, collect_sockets}, {packages, collect_packages},
                                  {nginx, collect_nginx}],
                     lists:member(Src, Sources)],
    {ok, {#{strategy => one_for_one, intensity => 10, period => 60},
          [#{id => collect_sink, start => {collect_sink, start_link, []},
             restart => permanent, shutdown => 5000, type => worker} | Collectors]}}.
