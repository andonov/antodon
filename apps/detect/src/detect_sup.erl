%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
-module(detect_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    {ok, {#{strategy => one_for_one, intensity => 10, period => 60},
          [#{id => detect_signals, start => {detect_signals, start_link, []},
             restart => permanent, shutdown => 5000, type => worker},
           #{id => detect_rules, start => {detect_rules, start_link, []},
             restart => permanent, shutdown => 5000, type => worker},
           #{id => detect_ioc, start => {detect_ioc, start_link, []},
             restart => permanent, shutdown => 5000, type => worker},
           #{id => detect_actors, start => {detect_actors, start_link, []},
             restart => permanent, shutdown => 5000, type => worker},
           #{id => detect_flows, start => {detect_flows, start_link, []},
             restart => permanent, shutdown => 5000, type => worker},
           #{id => detect_stage, start => {detect_stage, start_link, []},
             restart => permanent, shutdown => 5000, type => worker},
           #{id => detect_campaign, start => {detect_campaign, start_link, []},
             restart => permanent, shutdown => 5000, type => worker}]}}.
