%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_messenger_ext.erl — the Averato Messenger in Antodon: the owner's
%% chat with the host's agent and their notifications (docs/notifications.md).
%% eAgent's extension (eagent_ext_averato), kept to the Messenger: its chat
%% API, the owner's keys and pairings, its process and its notifications.
%% Left out: the agent network (the call_agent tool and its a2a_targets
%% section, the a2a route, memberships and publication): Antodon's agents
%% reach nothing beyond the host (local_only_tools_test).
-module(antodon_messenger_ext).
-behaviour(eagent_ext).

-export([extension/0]).

-define(ROUTES, [agent, messages, keys, pairings]).

extension() ->
    Full = eagent_ext_averato:extension(),
    (maps:with([public_prefixes, v1_paths, event_handlers, notify_channels], Full))#{
        routes => [R || {_, Handler, Opts} = R <- maps:get(routes, Full, []), Handler =:= averato_handler,
                        lists:member(Opts, ?ROUTES)],
        children => [C || #{id := eagent_averato} = C <- maps:get(children, Full, [])]}.
