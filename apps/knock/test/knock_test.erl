%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% knock_test.erl — two hosts' nodes, A and B, each with its key and the
%% other in its peers file: A knocks (a real UDP packet, caught here as the
%% helper would get it), B checks it and asks its helper to open SSH (the
%% helper and the audit log recorded); the same packet again is a replay;
%% a stranger's is refused. The key file is made once, mode 0600.
-module(knock_test).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

knock_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(Ctx) -> [
        {"A knocks, B opens SSH; a replay and a stranger are refused", fun() -> knock(Ctx) end},
        {"knocking an unknown or host-less peer", fun() -> errors(Ctx) end},
        {"the key file", fun() -> key(Ctx) end}
    ] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/kn" ++ integer_to_list(erlang:unique_integer([positive]))),
    _ = file:del_dir_r(Dir),       %% a run before may have left it (unique_integer starts again)
    ok = filelib:ensure_path(Dir),
    %% B: the receiver, its key made here
    {BPriv, BPub} = knock:load_key(filename:join(Dir, "b.key")),
    %% A: the sender, this node in the test
    {APriv, APub} = knock:load_key(filename:join(Dir, "a.key")),
    {ok, Udp} = gen_udp:open(0, [binary, {ip, {127, 0, 0, 1}}, {active, false}]),
    {ok, Port} = inet:port(Udp),
    ok = file:write_file(filename:join(Dir, "peers"),
                         iolist_to_binary(["b ", base64:encode(BPub), " 127.0.0.1:", integer_to_list(Port), "\n",
                                           "a ", base64:encode(APub), "\n",
                                           "lone ", base64:encode(BPub), "\n"])),
    application:set_env(knock, peers_file, filename:join(Dir, "peers")),
    application:set_env(knock, key_file, filename:join(Dir, "a.key")),
    ok = meck:new(respond_helper, [no_link, passthrough]),
    ok = meck:new(audit_log, [no_link, passthrough]),
    Me = self(),
    meck:expect(respond_helper, call_once, fun(<<"knock_take">>, _, _) -> timer:sleep(200), {error, {<<"not_configured">>, <<"off">>}} end),
    meck:expect(respond_helper, call, fun(A, P) -> persistent_term:get({?MODULE, to}, Me) ! {helper, A, P}, {ok, #{}} end),
    meck:expect(audit_log, append, fun(Ac, Act, Obj, D) -> persistent_term:get({?MODULE, to}, Me) ! {audit, Ac, Act, Obj, D}, {ok, 1} end),
    {ok, Pid} = knock:start_link(), unlink(Pid),
    #{dir => Dir, udp => Udp, port => Port, pid => Pid, b => {BPriv, BPub}, a => {APriv, APub}}.

cleanup(#{udp := U, pid := Pid}) ->
    gen_server:stop(Pid),
    gen_udp:close(U),
    meck:unload([respond_helper, audit_log]),
    [application:unset_env(knock, K) || K <- [peers_file, key_file]].

msgs() -> receive M -> [M | msgs()] after 100 -> [] end.

knock(#{udp := Udp, b := {BPriv, BPub}, a := {_, APub}}) ->
    persistent_term:put({?MODULE, to}, self()),
    %% A sends: a packet arrives at "b"'s port
    {ok, #{peer := <<"b">>, port := _, ttl_s := 120}} = knock:send(<<"b">>),
    {ok, {Src, _, Packet}} = gen_udp:recv(Udp, 0, 2000),
    ?assertEqual({127, 0, 0, 1}, Src),
    ?assertEqual(110, byte_size(Packet)),
    [{audit, <<"knock">>, <<"knock.sent">>, <<"b">>, _}] = msgs(),
    %% B's node checks it as the helper hands it over (B's state: B's key)
    Knock = #{<<"src">> => <<"198.51.100.20">>, <<"data">> => binary:encode_hex(Packet, lowercase), <<"at">> => 1},
    S0 = #{pub => BPub, priv => BPriv, seen => #{}, recent => []},
    Now = erlang:system_time(millisecond),
    S1 = knock:received(Knock, Now, S0),
    [{helper, <<"allow_ssh">>, #{ip := <<"198.51.100.20">>, ttl_s := 120, peer := <<"a">>}},
     {audit, <<"knock">>, <<"knock.ssh_opened">>, <<"198.51.100.20">>, #{peer := <<"a">>}}] = msgs(),
    [#{result := opened, peer := <<"a">>}] = maps:get(recent, S1),
    %% the same packet again: a replay, refused, nothing opened
    S2 = knock:received(Knock, Now + 1000, S1),
    [{audit, _, <<"knock.refused">>, _, #{why := <<"replayed (a)">>}}] = msgs(),
    [#{result := refused} | _] = maps:get(recent, S2),
    %% after the window the nonce is forgotten, but the knock is too old by then
    S3 = knock:received(Knock, Now + 61_000, S2),
    [{audit, _, <<"knock.refused">>, _, #{why := <<"too old", _/binary>>}}] = msgs(),
    ?assertEqual(#{}, maps:get(seen, S3)),
    %% a stranger's knock, and garbage
    {SPub, SPriv} = crypto:generate_key(eddsa, ed25519),
    Strange = knock_wire:encode(SPriv, SPub, BPub, Now, 120),
    _ = knock:received(Knock#{<<"data">> := binary:encode_hex(Strange)}, Now, S3),
    _ = knock:received(Knock#{<<"data">> := <<"zz">>}, Now, S3),
    [{audit, _, _, _, #{why := <<"from no known peer">>}}, {audit, _, _, _, #{why := <<"not a knock">>}}] = msgs(),
    %% the status: this host's line for a peer's file; the reader saw knocking off
    St = knock:status(),
    #{line := Line, peers := [_, _, _], public_key := Pub64, listening := false} = St,
    ?assertEqual(base64:encode(APub), Pub64),
    ?assertMatch([_, Pub64], binary:split(Line, <<" ">>)).

errors(_) ->
    {error, <<"no peer named nobody", _/binary>>} = knock:send(<<"nobody">>),
    {error, <<"lone has no host", _/binary>>} = knock:send(<<"lone">>).

key(#{dir := Dir}) ->
    F = filename:join(Dir, "new/c.key"),
    {Priv, Pub} = knock:load_key(F),
    ?assertEqual({Priv, Pub}, knock:load_key(F)),
    {ok, #file_info{mode = Mode}} = file:read_file_info(F),
    ?assertEqual(8#600, Mode band 8#777),
    ok = file:write_file(F, <<"short">>),
    ?assertError({bad_key_file, _}, knock:load_key(F)).

%% No key (here: its directory cannot be made): knocking is off, said in the
%% status; the process runs (a crash would take the node down).
no_key_test() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/knoff"),
    _ = file:del_dir_r(Dir),
    ok = filelib:ensure_path(Dir),
    ok = file:write_file(filename:join(Dir, "afile"), <<>>),
    application:set_env(knock, key_file, filename:join([Dir, "afile", "ed25519.key"])),
    try
        {ok, S} = knock:init([]),
        #{off := Why} = S,
        ?assertNotEqual(nomatch, binary:match(Why, <<"enotdir">>)),
        {reply, #{off := Why, listening := false}, S} = knock:handle_call(status, self(), S),
        {reply, {error, <<"port knocking is off: ", _/binary>>}, S} = knock:handle_call({send, <<"b">>}, self(), S)
    after
        application:unset_env(knock, key_file)
    end.
