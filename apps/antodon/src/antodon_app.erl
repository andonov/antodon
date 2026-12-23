%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_app.erl — after the agents, detection and response are up, make
%% sure the component agents exist (antodon_setup).
-module(antodon_app).
-behaviour(application).
-export([start/2, stop/1]).

start(_Type, _Args) ->
    {ok, Sup} = antodon_sup:start_link(),
    case application:get_env(antodon, setup_at_start, true) of
        true ->
            try antodon_setup:run()
            catch C:E:St -> logger:error("[antodon] setup failed: ~0p:~0p ~0p", [C, E, St])
            end;
        false -> ok
    end,
    {ok, Sup}.

stop(_State) -> ok.
