%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% evstore_seg.erl — the on-disk frame format shared by the WAL, the
%% segments and the block index:
%%
%%     <<Len:32, CRC32:32, Payload:Len/binary>>      Payload = term_to_binary(T)
%%
%% A frame is valid when it is complete and its CRC matches. A crash can
%% leave a torn frame only at the end of a file (files are only appended
%% to), so reading stops at the first invalid frame and reports where the
%% valid part ends; recovery truncates there.
-module(evstore_seg).

-export([frame/1, frame/2, append/2, read_frame/3, scan/1, scan_file/1, decode/1]).

-define(HEADER, 8).
-define(MAX_FRAME, 1 bsl 30).

%% A frame for T (term_to_binary), optionally compressed.
-spec frame(term()) -> iodata().
frame(T) -> frame(T, []).

-spec frame(term(), list()) -> iodata().
frame(T, Opts) ->
    Payload = term_to_binary(T, Opts),
    [<<(byte_size(Payload)):32, (erlang:crc32(Payload)):32>>, Payload].

%% Append a frame to an open raw file (positioned at its end) and make it
%% durable. Returns the frame's offset and total length.
-spec append(file:fd(), iodata()) -> {ok, non_neg_integer(), pos_integer()} | {error, term()}.
append(Fd, Frame) ->
    Len = iolist_size(Frame),
    case file:position(Fd, eof) of
        {ok, Offset} ->
            case file:write(Fd, Frame) of
                ok ->
                    case file:datasync(Fd) of
                        ok -> {ok, Offset, Len};
                        {error, _} = E -> E
                    end;
                {error, _} = E -> E
            end;
        {error, _} = E -> E
    end.

%% Read and check one frame at Offset (Len: the whole frame).
-spec read_frame(file:fd(), non_neg_integer(), pos_integer()) -> {ok, term()} | {error, term()}.
read_frame(Fd, Offset, Len) ->
    case file:pread(Fd, Offset, Len) of
        {ok, <<L:32, Crc:32, Payload:L/binary>>} when L + ?HEADER =:= Len ->
            case erlang:crc32(Payload) of
                Crc -> decode(Payload);
                _ -> {error, crc_mismatch}
            end;
        {ok, _} -> {error, short_frame};
        eof -> {error, eof};
        {error, _} = E -> E
    end.

%% All valid frames of a binary, in order: {Terms, ValidBytes}. ValidBytes
%% is where the valid part ends (the whole binary when nothing is torn).
-spec scan(binary()) -> {[{non_neg_integer(), pos_integer(), term()}], non_neg_integer()}.
scan(Bin) -> scan(Bin, 0, []).

-spec scan_file(file:filename()) -> {ok, [{non_neg_integer(), pos_integer(), term()}], non_neg_integer()}
                                    | {error, term()}.
scan_file(Path) ->
    case file:read_file(Path) of
        {ok, Bin} -> {Frames, Valid} = scan(Bin), {ok, Frames, Valid};
        {error, enoent} -> {ok, [], 0};
        {error, _} = E -> E
    end.

-spec decode(binary()) -> {ok, term()} | {error, term()}.
decode(Payload) ->
    try {ok, binary_to_term(Payload, [safe])}
    catch error:badarg -> {error, bad_term}
    end.

%% -- Internal -----------------------------------------------------------------

scan(Bin, At, Acc) ->
    case Bin of
        <<_:At/binary, L:32, Crc:32, Payload:L/binary, _/binary>> when L =< ?MAX_FRAME ->
            case erlang:crc32(Payload) =:= Crc andalso decode(Payload) of
                {ok, T} -> scan(Bin, At + ?HEADER + L, [{At, ?HEADER + L, T} | Acc]);
                _ -> {lists:reverse(Acc), At}
            end;
        _ ->
            {lists:reverse(Acc), At}
    end.
