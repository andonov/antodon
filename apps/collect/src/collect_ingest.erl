%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% collect_ingest.erl — the collectors' default sink: records become OCSF
%% events (ocsf), go to the event store (evstore), then to the detection
%% stage (detect); collect_sink keeps the counts and recent records.
%%
%% ok tells the collector the batch is safe and its cursor may move on.
%% A busy store answers {error, busy}: the collector keeps the batch and
%% tries again (back-pressure). Without a store (none configured) or for
%% records that cannot be mapped, the batch is acknowledged and the loss
%% is counted, so a collector never stalls on what will not change.
-module(collect_ingest).

-export([deliver/1]).

-spec deliver([map()]) -> ok | {error, term()}.
deliver(Records) ->
    {Events, Failed} = lists:foldl(fun(R, {Es, F}) ->
                           case ocsf:from_record(R) of
                               {ok, E} -> {[E | Es], F};
                               {error, _} -> {Es, F + 1}
                           end
                       end, {[], 0}, Records),
    Failed > 0 andalso evstore:count(invalid, Failed),
    Stored = lists:reverse(Events),
    case store(Stored) of
        ok ->
            catch detect:events(Stored),
            catch collect_sink:deliver(Records),
            ok;
        {error, _} = E ->
            E
    end.

store([]) -> ok;
store(Events) ->
    case catch evstore:append(Events) of
        {ok, _Seqs} -> ok;
        {error, busy} -> {error, busy};
        {error, no_store} -> ok;               %% counted as not stored by evstore's status
        {error, {invalid, _, _} = Why} ->
            logger:warning("[collect_ingest] the store refused a batch of ~b: ~0p", [length(Events), Why]),
            ok;
        Other ->
            {error, Other}
    end.
