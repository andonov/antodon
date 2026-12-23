%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% respond_helper_test.erl — the client against the real antodon-helper
%% binary (built by `make helper`), serving with its dry-run backend.
-module(respond_helper_test).
-include_lib("eunit/include/eunit.hrl").

-export([start_helper/1, stop_helper/1, start_helper_available/0]).

start_helper_available() -> helper_bin() =/= false.

helper_test_() ->
    case helper_bin() of
        false -> {"antodon-helper not built (make helper): skipped", []};
        _ -> {setup, fun() -> start_helper("rh") end, fun stop_helper/1, fun(Ctx) -> [
                 {"ping and firewall state", fun() -> ping(Ctx) end},
                 {"a block, and the helper's refusals", fun() -> block(Ctx) end},
                 {"the helper restarts: the client reconnects", fun() -> reconnect(Ctx) end}
             ] end}
    end.

ping(_Ctx) ->
    {ok, #{<<"pong">> := true}} = respond_helper:ping(),
    {ok, #{<<"blocks">> := [], <<"table_present">> := false}} = respond_helper:firewall_state().

block(#{dir := Dir}) ->
    {ok, #{<<"ip">> := <<"203.0.113.9">>, <<"expires_at">> := _}} =
        respond_helper:call(<<"block_ip">>, #{ip => <<"203.0.113.9">>, ttl_s => 3600, reason => <<"test">>}),
    {error, {<<"lockout">>, _}} = respond_helper:call(<<"block_ip">>, #{ip => <<"127.0.0.1">>, ttl_s => 60}),
    {error, {<<"unknown_action">>, _}} = respond_helper:call(<<"exec">>, #{cmd => <<"id">>}),
    {ok, Script} = file:read_file(filename:join(Dir, "nft.jsonl")),
    ?assertNotEqual(nomatch, binary:match(Script, <<"203.0.113.9">>)).

reconnect(#{dir := Dir} = Ctx) ->
    stop_process(Ctx),
    {error, unavailable} = respond_helper:ping(),
    _ = start_process(Dir),
    {ok, #{<<"pong">> := true}} = respond_helper:ping().

%% -- running the helper (also used by respond_test) -----------------------------------

start_helper(Name) ->
    %% a short path: Unix socket paths are limited to 108 bytes
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/" ++ Name ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    ok = file:write_file(filename:join(Dir, "helper.toml"),
                         io_lib:format("socket = \"~s/h.sock\"~nsocket_group = \"\"~nallowed_uid = ~s~n"
                                       "state_file = \"~s/blocks.json\"~nbackend = \"dry-run:~s/nft.jsonl\"~n",
                                       [Dir, string:trim(os:cmd("id -u")), Dir, Dir])),
    Port = start_process(Dir),
    case whereis(respond_helper) of undefined -> ok; Old -> gen_server:stop(Old) end,
    {ok, C} = respond_helper:start_link(#{socket => filename:join(Dir, "h.sock")}), unlink(C),
    #{dir => Dir, port => Port}.

start_process(Dir) ->
    Sock = filename:join(Dir, "h.sock"),
    _ = file:delete(Sock),
    Port = open_port({spawn_executable, helper_bin()},
                     [{args, ["serve", "--config", filename:join(Dir, "helper.toml")]}, exit_status, stderr_to_stdout]),
    wait_for(Sock, 100),
    put(helper_port, Port),
    Port.

stop_helper(#{dir := Dir} = Ctx) ->
    catch gen_server:stop(respond_helper),
    stop_process(Ctx),
    file:del_dir_r(Dir).

%% only this test's helper: matched by its config file
stop_process(#{dir := Dir}) ->
    os:cmd("pkill -f 'antodon-helper serve --config " ++ Dir ++ "/'"),
    timer:sleep(100).

wait_for(_Path, 0) -> error(helper_did_not_start);
wait_for(Path, N) ->
    %% a socket: filelib:is_file/1 is false for it
    case file:read_file_info(Path) of
        {ok, _} -> ok;
        _ -> timer:sleep(30), wait_for(Path, N - 1)
    end.

helper_bin() ->
    Root = filename:dirname(filename:dirname(filename:dirname(code:lib_dir(respond)))),
    Candidates = [filename:join([element(2, file:get_cwd()), "helper", "target", "debug", "antodon-helper"]),
                  filename:join([Root, "helper", "target", "debug", "antodon-helper"])],
    case [C || C <- Candidates, filelib:is_file(C)] of
        [B | _] -> B;
        [] -> false
    end.
