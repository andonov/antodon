%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
-module(fleet_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    {ok, {#{strategy => one_for_one, intensity => 5, period => 60},
          [#{id => fleet_ctl, start => {fleet_ctl, start_link, []}, restart => permanent, shutdown => 5000,
             type => worker, modules => [fleet_ctl]}]}}.
