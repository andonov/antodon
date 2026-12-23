%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
-module(netaudit_app).
-behaviour(application).
-export([start/2, stop/1]).

start(_Type, _Args) -> netaudit_sup:start_link().
stop(_State) -> ok.
