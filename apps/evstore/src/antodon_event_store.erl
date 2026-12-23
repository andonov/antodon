%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_event_store.erl — what an event store offers Antodon (spec
%% §10.2). evstore (Erlang segments) is the one implementation; another
%% backend for large installations would implement the same callbacks.
-module(antodon_event_store).

%% Store OCSF events durably: {ok, Seqs} once they are on disk.
-callback append([map()]) -> {ok, [pos_integer()]} | {error, term()}.
%% Store without waiting for the disk (still durable in the next batch).
-callback append_async([map()]) -> ok | {error, busy}.
%% Events matching a filter, a page at a time (evstore_query).
-callback query(map(), map()) -> {ok, map()} | {error, term()}.
%% Counts and state for health, metrics and the UI.
-callback status() -> map().
