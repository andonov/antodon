%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
-module(respond_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    {ok, {#{strategy => one_for_one, intensity => 10, period => 60},
          [#{id => M, start => {M, start_link, []}, restart => permanent, shutdown => 5000, type => worker}
           || M <- [respond_helper, respond_guard, respond_verify]]}}.
