%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
-module(audit_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    Children = case audit_log:dir() of
        undefined ->
            logger:warning("[audit] no audit directory (ANTODON_AUDIT_DIR): the audit log is off"),
            [];
        _ ->
            [#{id => audit_log, start => {audit_log, start_link, []}, restart => permanent,
               shutdown => 10_000, type => worker}]
    end,
    {ok, {#{strategy => one_for_one, intensity => 5, period => 60}, Children}}.
