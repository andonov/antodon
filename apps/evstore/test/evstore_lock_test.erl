%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% evstore_lock_test.erl — one writer per store: a second node is refused,
%% a lock left by a node that died is taken over.
-module(evstore_lock_test).
-include_lib("eunit/include/eunit.hrl").

lock_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun(D) -> {"a lock of a process that is gone is taken over", fun() -> stale(D) end} end,
        fun(D) -> {"a live Erlang VM holding it: refused", fun() -> held(D) end} end,
        fun(D) -> {"a clean stop removes the lock", fun() -> clean(D) end} end
    ]}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/lock_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    ok = evstore:init_counters(),
    [catch gen_server:stop(N) || N <- [evstore_writer, evstore_index], whereis(N) =/= undefined],
    {ok, I} = evstore_index:start_link(Dir), unlink(I),
    Dir.

cleanup(Dir) ->
    [catch gen_server:stop(N) || N <- [evstore_writer, evstore_index], whereis(N) =/= undefined],
    file:del_dir_r(Dir).

lock(Dir) -> filename:join(Dir, "LOCK").

stale(Dir) ->
    ok = file:write_file(lock(Dir), <<"4194000">>),         %% no such process
    {ok, W} = evstore_writer:start_link(Dir), unlink(W),
    ?assertEqual({ok, list_to_binary(os:getpid())}, file:read_file(lock(Dir))).

held(Dir) ->
    %% a process that looks like another node's VM
    Port = open_port({spawn, "bash -c 'exec -a beam.smp sleep 30'"}, []),   %% bash: dash has no exec -a
    {os_pid, Pid} = erlang:port_info(Port, os_pid),
    timer:sleep(100),
    ok = file:write_file(lock(Dir), integer_to_list(Pid)),
    process_flag(trap_exit, true),
    {error, {store_in_use, P}} = evstore_writer:start_link(Dir),
    ?assertEqual(integer_to_list(Pid), P),
    process_flag(trap_exit, false),
    os:cmd("kill " ++ integer_to_list(Pid)), catch port_close(Port).

clean(Dir) ->
    {ok, W} = evstore_writer:start_link(Dir), unlink(W),
    true = filelib:is_regular(lock(Dir)),
    ok = gen_server:stop(evstore_writer),
    false = filelib:is_regular(lock(Dir)).
