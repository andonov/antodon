%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% evstore_recover.erl — bringing a day's segments and its block index
%% back in step at start-up (spec §10.2, crash recovery).
%%
%% The index can lag behind the segments: a seal cut short between the
%% segment write and the index write, an index file damaged (its valid
%% prefix survives, evstore_seg:scan/1) or deleted. Blocks are appended in
%% order, so everything past the end of a segment's last indexed block is
%% unindexed: only that part is read, its complete blocks are indexed, and
%% a torn tail is cut off. A day whose index is intact costs one file size
%% check per segment.
-module(evstore_recover).

-export([segments/5]).

%% Index what the segments hold beyond the entries (appending to the open
%% index file Idx). Returns the entries added, in order.
-spec segments(file:filename(), binary(), [evstore_index:entry()], file:fd(), [pos_integer()]) ->
    [evstore_index:entry()].
segments(DDir, Day, Entries, Idx, SegNos) ->
    lists:append([segment(DDir, Day, N, Entries, Idx) || N <- lists:sort(SegNos)]).

segment(DDir, Day, N, Entries, Idx) ->
    Path = filename:join(DDir, io_lib:format("seg-~4..0B.dat", [N])),
    IndexedEnd = lists:max([0 | [O + L || #{seg := S, offset := O, len := L} <- Entries, S =:= N]]),
    case filelib:file_size(Path) of
        Size when Size =< IndexedEnd -> [];
        Size ->
            {ok, Fd} = file:open(Path, [read, write, raw, binary]),
            try
                {ok, Bin} = file:pread(Fd, IndexedEnd, Size - IndexedEnd),
                {Frames, Valid} = evstore_seg:scan(Bin),
                case IndexedEnd + Valid < Size of
                    true ->
                        logger:notice("[evstore] ~s: segment ~b had a torn tail (~b bytes), cut off",
                                      [Day, N, Size - IndexedEnd - Valid]),
                        {ok, _} = file:position(Fd, IndexedEnd + Valid),
                        ok = file:truncate(Fd),
                        ok = file:datasync(Fd);
                    false -> ok
                end,
                [begin
                     E = evstore_index:entry(Day, N, {IndexedEnd + Off, Len}, Recs),
                     {ok, _, _} = evstore_seg:append(Idx, evstore_seg:frame(E)),
                     logger:notice("[evstore] ~s: indexed block at segment ~b offset ~b (missing from blocks.idx)",
                                   [Day, N, IndexedEnd + Off]),
                     E
                 end || {Off, Len, {block, Recs}} <- Frames]
            after
                file:close(Fd)
            end
    end.
