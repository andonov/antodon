%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% evstore_sup.erl — the index first (the writer adds to it at start).
-module(evstore_sup).
-behaviour(supervisor).

-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    ok = evstore:init_counters(),
    Dir = evstore:dir(),
    {ok, {#{strategy => rest_for_one, intensity => 5, period => 60},
          [#{id => evstore_index, start => {evstore_index, start_link, [Dir]},
             restart => permanent, shutdown => 5000, type => worker},
           #{id => evstore_writer, start => {evstore_writer, start_link, [Dir]},
             restart => permanent, shutdown => 30000, type => worker},
           #{id => evstore_retention, start => {evstore_retention, start_link, [Dir]},
             restart => permanent, shutdown => 5000, type => worker}]}}.
