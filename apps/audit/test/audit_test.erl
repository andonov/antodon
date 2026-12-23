%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% audit_test.erl — the audit log's chain: appended, synced, kept across
%% restarts, and every kind of tampering found by audit_verify.
-module(audit_test).
-include_lib("eunit/include/eunit.hrl").

audit_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun(D) -> {"append, head, list, verify", fun() -> basics(D) end} end,
        fun(D) -> {"the chain continues after a restart", fun() -> restart(D) end} end,
        fun(D) -> {"tampering is found where it happened", fun() -> tampering(D) end} end,
        fun(D) -> {"garbage after the last record", fun() -> garbage(D) end} end
    ]}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/audit_" ++ integer_to_list(erlang:unique_integer([positive]))),
    case whereis(audit_log) of undefined -> ok; Old -> gen_server:stop(Old) end,
    {ok, P} = audit_log:start_link(#{dir => Dir}), unlink(P),
    Dir.

cleanup(Dir) ->
    catch gen_server:stop(audit_log),
    file:del_dir_r(Dir).

fill(N) ->
    [element(2, {ok, _} = audit_log:append(<<"Anto">>, <<"action.executed">>, <<"203.0.113.", (integer_to_binary(I))/binary>>,
                                #{action => <<"block_ip">>, ttl_s => 3600, ok => true, n => I}))
     || I <- lists:seq(1, N)].

basics(Dir) ->
    {0, <<0:256>>} = audit_log:head(),
    ?assertEqual(lists:seq(1, 5), fill(5)),
    {5, H} = audit_log:head(),
    [#{seq := 3, actor := <<"Anto">>, object := <<"203.0.113.3">>, data := #{n := 3}}, #{seq := 4}] =
        audit_log:list(#{from_seq => 3, limit => 2}),
    {ok, #{records := 5, head := {5, H}}} = audit_verify:dir(Dir),
    {error, not_running} = begin gen_server:stop(audit_log), audit_log:append(null, <<"x">>, null, #{}) end.

restart(Dir) ->
    fill(3),
    gen_server:stop(audit_log),
    {ok, P} = audit_log:start_link(#{dir => Dir}), unlink(P),
    {3, _} = audit_log:head(),
    {ok, 4} = audit_log:append(<<"antodon">>, <<"kill_switch.on">>, null, #{}),
    {ok, #{records := 4}} = audit_verify:dir(Dir).

%% Rewrite the log's terms (as someone with write access to the file could).
rewrite(Dir, F) ->
    gen_server:stop(audit_log),
    File = audit_log:file(Dir),
    {ok, L} = disk_log:open([{name, rw}, {file, File}, {type, halt}, {format, internal}]),
    Terms = read_all(rw, start, []),
    ok = disk_log:truncate(rw),
    ok = disk_log:log_terms(rw, F(Terms)),
    ok = disk_log:close(L).

read_all(L, C, Acc) ->
    case disk_log:chunk(L, C) of
        eof -> Acc;
        {C1, Ts} -> read_all(L, C1, Acc ++ Ts)
    end.

tampering(Dir) ->
    Cases = [
        {"an edited object", fun(Ts) -> edit(3, fun(R) -> R#{object := <<"198.51.100.1">>} end, Ts) end,
         3, <<"hash does not match the record (edited)">>},
        {"edited data", fun(Ts) -> edit(2, fun(R) -> R#{data := #{action => <<"unblock_ip">>}} end, Ts) end,
         2, <<"data does not match its data_hash (edited)">>},
        {"a removed record", fun(Ts) -> [T || #{seq := S} = T <- Ts, S =/= 4] end,
         4, <<"record 5 where 4 was expected (removed or reordered)">>},
        {"reordered records", fun([A, B | Rest]) -> [B, A | Rest] end,
         1, <<"record 2 where 1 was expected (removed or reordered)">>},
        %% edited and re-hashed: its own hash fits, the next record's link does not
        {"an edited, re-hashed record", fun(Ts) -> edit(2, fun(R) ->
                                                    R1 = R#{actor := <<"nobody">>},
                                                    R1#{hash := audit_log:record_hash(R1)} end, Ts) end,
         3, <<"prev_hash is not the previous record's hash">>}],
    lists:foreach(fun({Name, F, Seq, Why}) ->
                      catch gen_server:stop(audit_log),
                      ok = file:del_dir_r(Dir),
                      {ok, P} = audit_log:start_link(#{dir => Dir}), unlink(P),
                      fill(6),
                      rewrite(Dir, F),
                      ?assertEqual({Name, {error, #{seq => Seq, reason => Why, records_ok => Seq - 1}}},
                                   {Name, audit_verify:dir(Dir)})
                  end, Cases),
    {ok, P} = audit_log:start_link(#{dir => Dir}), unlink(P).

garbage(Dir) ->
    fill(3),
    gen_server:stop(audit_log),
    {ok, Fd} = file:open(audit_log:file(Dir), [append, raw, binary]),
    ok = file:write(Fd, <<"not a disk_log term, appended by hand">>),
    ok = file:close(Fd),
    {error, #{seq := 4, records_ok := 3, reason := Why}} = audit_verify:dir(Dir),
    ?assertMatch({match, _}, re:run(Why, <<"^\\d+ unreadable bytes$">>)),
    %% the writer keeps the damaged file, carries the 3 records over and
    %% records the repair as the 4th; the chain goes on
    {ok, P} = audit_log:start_link(#{dir => Dir}), unlink(P),
    {4, _} = audit_log:head(),
    [#{seq := 4, action := <<"audit.repaired">>, data := #{records_kept := 3, damaged_after_seq := 3,
                                                           damaged_file := <<"audit.LOG.damaged-", _/binary>>}}] =
        audit_log:list(#{from_seq => 4}),
    {ok, 5} = audit_log:append(null, <<"after.repair">>, null, #{}),
    {ok, #{records := 5}} = audit_verify:dir(Dir),
    %% the damaged file is kept as it was, and still fails
    [Kept] = filelib:wildcard(filename:join(Dir, "audit.LOG.damaged-*")),
    {error, #{seq := 4, records_ok := 3}} = audit_verify:file(Kept).

edit(Seq, F, Ts) -> [case T of #{seq := Seq} -> F(T); _ -> T end || T <- Ts].
