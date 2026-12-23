%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% netaudit_test.erl — a run against a fake helper (a Unix socket answering
%% net_snapshot and docker_snapshot with the synthetic host of
%% netaudit_analyze_test, over 1 MB): the report, its findings raised, the
%% audit's stale ones cleared, others left alone; an old helper; the
%% listening sockets read from /proc/net.
-module(netaudit_test).
-include_lib("eunit/include/eunit.hrl").

run_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [
        {"a run: report, findings raised, stale ones cleared", fun run/0},
        {"a helper without the network snapshots", fun old_helper/0}
    ] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/na" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    Sock = filename:join(Dir, "h.sock"),
    Helper = fake_helper(Sock),
    os:putenv("ANTODON_HELPER_SOCKET", Sock),
    case whereis(respond_helper) of undefined -> ok; Old -> gen_server:stop(Old) end,
    application:set_env(netaudit, every_minutes, 0),
    %% the host's sockets: SSH and a database listening on all addresses
    ok = filelib:ensure_path(filename:join(Dir, "net")),
    ok = file:write_file(filename:join([Dir, "net", "tcp"]),
                         <<"  sl  local_address rem_address   st\n"
                           "   0: 00000000:0016 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 1001 1\n"
                           "   1: 00000000:0CEA 00000000:0000 0A 00000000:00000000 00:00000000 00000000   113        0 1002 1\n">>),
    application:set_env(netaudit, proc_dir, Dir),
    {ok, Pid} = netaudit:start_link(), unlink(Pid),
    %% the monitor: its name taken, its functions recorded
    Mon = spawn(fun() -> receive stop -> ok end end),
    register(eagent_monitor, Mon),
    ok = meck:new(eagent_monitor, [non_strict, no_link]),
    %% to the test running (setup runs in a process of its own)
    To = fun() -> persistent_term:get({?MODULE, test}) end,
    meck:expect(eagent_monitor, raise, fun(I, K, F) -> To() ! {raise, I, K, F}, {ok, #{id => K}} end),
    meck:expect(eagent_monitor, clear, fun(I, K) -> To() ! {clear, I, K}, ok end),
    meck:expect(eagent_monitor, alerts,
                fun(#{instance := <<"firewall">>}) ->
                        [#{key => <<"netaudit:exposed:v4:tcp/3306">>, status => <<"open">>},       %% gone: cleared
                         #{key => <<"netaudit:docker:db:5432/tcp">>, status => <<"open">>},        %% still there
                         #{key => <<"finding:ssh-brute|1.2.3.4">>, status => <<"open">>}];        %% not the audit's
                   (_) -> []
                end),
    #{dir => Dir, helper => Helper, pid => Pid, mon => Mon}.

cleanup(#{helper := H, pid := Pid, mon := Mon}) ->
    meck:unload(eagent_monitor),
    Mon ! stop,
    gen_server:stop(Pid),
    exit(H, kill),
    os:unsetenv("ANTODON_HELPER_SOCKET"),
    application:unset_env(netaudit, every_minutes),
    application:unset_env(netaudit, proc_dir).

run() ->
    put_mode(new),
    {ok, R} = netaudit:run(),
    #{findings := Fs, containers := [_, _], exposures := [_ | _], errors := Errors, took_ms := _} = R,
    ?assertEqual(#{}, Errors),
    {ok, R} = netaudit:last(),
    Raised = collect(raise),
    ?assertEqual(length(Fs), length(Raised)),
    %% the host's SSH (allowed by ufw) and the database port 3306 (dropped by ufw)
    ?assert(lists:keymember(<<"netaudit:exposed:v4:tcp/22">>, 2, Raised)),
    ?assertNot(lists:keymember(<<"netaudit:exposed:v4:tcp/3306">>, 2, Raised)),
    {<<"firewall">>, <<"netaudit:docker:db:5432/tcp">>, F} = lists:keyfind(<<"netaudit:docker:db:5432/tcp">>, 2, Raised),
    #{kind := finding, severity_id := 4, title := _, description := D, data := #{recommendation := _}} = F,
    ?assertNotEqual(nomatch, binary:match(D, <<"What to do: ">>)),
    %% the network's findings on the network component
    ?assert(lists:keymember(<<"netaudit:sysctl:rp-filter-off">>, 2, [{I, K, x} || {I, K, _} <- Raised, I =:= <<"network">>])),
    %% only the audit's stale finding is cleared
    ?assertEqual([{<<"firewall">>, <<"netaudit:exposed:v4:tcp/3306">>}], [{I, K} || {I, K, _} <- collect(clear)]),
    %% the report is JSON (the API sends it)
    _ = jsx:encode(R).

old_helper() ->
    put_mode(old),
    {error, Why} = netaudit:run(),
    ?assertNotEqual(nomatch, binary:match(Why, <<"update antodon-helper">>)),
    {ok, #{error := _}} = netaudit:last(),
    ?assertEqual([], collect(raise)),
    ?assertEqual([], collect(clear)).

listeners_test() ->
    Tcp = <<"  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"
            "   0: 00000000:0016 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 1001 1\n"
            "   1: 0100007F:18EB 00000000:0000 0A 00000000:00000000 00:00000000 00000000   113        0 1002 1\n">>,
    Read = fun("/proc/net/tcp") -> {ok, Tcp}; (_) -> {error, enoent} end,
    [#{proto := tcp, local := {<<"0.0.0.0">>, 22}, state := 16#0A},
     #{proto := tcp, local := {<<"127.0.0.1">>, 6379}}] = netaudit:listeners(Read).

%% -- the fake helper ----------------------------------------------------------------

put_mode(M) ->
    persistent_term:put({?MODULE, test}, self()),
    persistent_term:put({?MODULE, mode}, M).

collect(Tag) ->
    receive
        {Tag, I, K, F} -> [{I, K, F} | collect(Tag)];
        {Tag, I, K} -> [{I, K, x} | collect(Tag)]
    after 200 -> []
    end.

fake_helper(Sock) ->
    _ = file:delete(Sock),
    Me = self(),
    P = spawn(fun() ->
                  {ok, L} = gen_tcp:listen(0, [{ifaddr, {local, Sock}}, binary, {packet, line}, {active, false},
                                               {buffer, 65536}]),
                  Me ! listening,
                  accept(L)
              end),
    receive listening -> P after 5000 -> error(no_fake_helper) end.

accept(L) ->
    {ok, S} = gen_tcp:accept(L),
    {ok, Line} = gen_tcp:recv(S, 0, 5000),
    #{<<"id">> := Id, <<"action">> := A} = json:decode(string:trim(Line)),
    Reply = case {persistent_term:get({?MODULE, mode}), A} of
        {old, _} -> #{id => Id, ok => false, error => #{code => <<"unknown_action">>, message => <<"not an action">>}};
        {new, <<"net_snapshot">>} ->
            %% over 1 MB: more than the line buffer of the client's own connection
            Net = netaudit_analyze_test:net(),
            #{id => Id, ok => true, result => Net#{<<"links">> => [#{<<"pad">> => binary:copy(<<"x">>, 1_200_000)}]}};
        {new, <<"docker_snapshot">>} -> #{id => Id, ok => true, result => netaudit_analyze_test:docker()}
    end,
    ok = gen_tcp:send(S, [json:encode(Reply), $\n]),
    gen_tcp:close(S),
    accept(L).
