%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% audit_verify.erl — check the audit log's chain from its first record
%% (FR-SP-05; `antodon verify-audit`, sys-guard in R1). Opens the file read
%% only, under its own name, so it runs beside the writer.
%%
%%   {ok, #{records := N, head := {Seq, Hash}}}
%%   {error, #{seq := Seq, reason := Why, records_ok := N}}
%%     the first record that does not fit: a seq out of order (removed or
%%     reordered records), a prev_hash that is not the previous record's
%%     hash, a hash or data_hash that does not match its content (edited),
%%     or unreadable bytes.
-module(audit_verify).

-export([file/1, dir/1]).

-spec dir(string()) -> {ok, map()} | {error, map()}.
dir(Dir) -> file(audit_log:file(Dir)).

-spec file(string()) -> {ok, map()} | {error, map()}.
file(File) ->
    case filelib:is_regular(File) of
        false -> {ok, #{records => 0, head => {0, <<0:256>>}}};
        true ->
            Name = {audit_verify, make_ref()},
            case disk_log:open([{name, Name}, {file, File}, {type, halt}, {format, internal}, {mode, read_only}]) of
                {ok, Name} ->
                    try walk(Name, start, {0, <<0:256>>})
                    after disk_log:close(Name)
                    end;
                {error, Why} -> {error, #{seq => 1, reason => iolist_to_binary(io_lib:format("cannot open: ~0p", [Why])),
                                          records_ok => 0}}
            end
    end.

walk(Log, _Cont, Head0) ->
    Step = fun(_Terms, {error, _} = E) -> E;
              (Terms, {ok, Head}) -> check(Terms, Head)
           end,
    case audit_log:fold(Log, Step, {ok, Head0}) of
        {ok, {ok, {Seq, _} = Head}} -> {ok, #{records => Seq, head => Head}};
        {_, {error, _} = E} -> E;
        {damaged, _, {error, _} = E} -> E;
        {damaged, Why, {ok, {Seq, _}}} -> bad(Seq + 1, Why, Seq)
    end.

check([], Head) -> {ok, Head};
check([R | Rest], {Seq, Prev}) ->
    case R of
        #{seq := S} when S =/= Seq + 1 ->
            bad(Seq + 1, iolist_to_binary(io_lib:format("record ~0p where ~b was expected (removed or reordered)", [S, Seq + 1])), Seq);
        #{prev_hash := P} when P =/= Prev ->
            bad(Seq + 1, <<"prev_hash is not the previous record's hash">>, Seq);
        #{data := D, data_hash := DH} = Rec ->
            case audit_log:data_hash(D) =:= DH of
                false -> bad(Seq + 1, <<"data does not match its data_hash (edited)">>, Seq);
                true ->
                    case catch audit_log:record_hash(Rec) of
                        H when H =:= map_get(hash, Rec) -> check(Rest, {Seq + 1, H});
                        _ -> bad(Seq + 1, <<"hash does not match the record (edited)">>, Seq)
                    end
            end;
        _ -> bad(Seq + 1, <<"not an audit record">>, Seq)
    end.

bad(Seq, Why, Ok) -> {error, #{seq => Seq, reason => Why, records_ok => Ok}}.
