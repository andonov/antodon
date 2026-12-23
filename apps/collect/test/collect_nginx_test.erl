%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% collect_nginx_test.erl — nginx's access log followed: from the end, what
%% is appended, across a rotation and a missing file, at most max_lines a
%% poll; the combined format parsed (IPv4, IPv6); the records valid OCSF
%% events (and openvpn's and the firewall's, from the journal).
-module(collect_nginx_test).
-include_lib("eunit/include/eunit.hrl").

-export([deliver/1]).

deliver(Records) -> collect_nginx_test_sink ! {records, Records}, ok.

line(Ip, Path, Status) ->
    iolist_to_binary([Ip, " - - [22/Dec/2026:22:08:28 +0000] \"GET ", Path, " HTTP/1.1\" ", integer_to_binary(Status),
                      " 162 \"-\" \"curl/8.5\"\n"]).

parse_test() ->
    {ok, #{src_ip := <<"198.18.72.22">>, method := <<"GET">>, path := <<"/.env">>, status := 404, bytes := 162,
           user_agent := <<"curl/8.5">>, time := T}} = collect_nginx:parse_line(string:trim(line("198.18.72.22", "/.env", 404))),
    ?assertEqual(1797977308000, T),
    %% IPv6, written in its one form
    {ok, #{src_ip := <<"2001:db8::66">>}} = collect_nginx:parse_line(string:trim(line("2001:0db8::0066", "/", 200))),
    %% a request line nginx could not read ("400" with "-" or garbage) still counts
    {ok, #{status := 400, method := <<>>}} =
        collect_nginx:parse_line(<<"198.18.10.80 - - [22/Dec/2026:22:08:28 +0000] \"\\x16\\x03\\x01\" 400 157 \"-\" \"-\"">>),
    error = collect_nginx:parse_line(<<"not a log line">>),
    error = collect_nginx:parse_line(<<"999.1.1.1 - - [22/Dec/2026:22:08:28 +0000] \"GET / HTTP/1.1\" 200 1 \"-\" \"-\"">>).

follow_test() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/nginx_follow"),
    _ = file:del_dir_r(Dir),
    ok = filelib:ensure_path(Dir),
    Log = filename:join(Dir, "access.log"),
    ok = file:write_file(Log, line("192.0.2.1", "/old", 200)),        %% history: not read
    catch unregister(collect_nginx_test_sink),
    register(collect_nginx_test_sink, self()),
    {ok, P} = collect_nginx:start_link(#{nginx_logs => [Log, filename:join(Dir, "missing.log")], nginx_poll_ms => 60_000,
                                         nginx_max_lines => 3, sink => {?MODULE, deliver}}),
    try
        Poll = fun() -> P ! poll, _ = sys:get_state(P), receive {records, Rs} -> Rs after 200 -> [] end end,
        [] = Poll(),
        %% appended, the last line half written: two now, the third when it is complete
        ok = file:write_file(Log, [line("192.0.2.2", "/.env", 404), line("192.0.2.3", "/a", 200), <<"192.0.2.4 - - [22/De">>],
                             [append]),
        [#{source := nginx, type := http_request, outcome := failure, fields := #{src_ip := <<"192.0.2.2">>}},
         #{outcome := success, fields := #{src_ip := <<"192.0.2.3">>}}] = Poll(),
        ok = file:write_file(Log, <<"c/2026:22:08:28 +0000] \"GET /b HTTP/1.1\" 404 1 \"-\" \"-\"\n">>, [append]),
        [#{fields := #{src_ip := <<"192.0.2.4">>, path := <<"/b">>}}] = Poll(),
        %% rotated: the new file from its start
        ok = file:rename(Log, Log ++ ".1"),
        ok = file:write_file(Log, line("192.0.2.5", "/new", 200)),
        [#{fields := #{src_ip := <<"192.0.2.5">>}}] = Poll(),
        %% a flood: max_lines a poll, the rest dropped and counted
        ok = file:write_file(Log, [line("192.0.2.6", "/f", 404) || _ <- lists:seq(1, 5)], [append]),
        3 = length(Poll()),
        #{dropped := 2, requests := 7, files := #{Log := #{offset := _}} = Files} = collect_nginx:status(),
        ?assertEqual(missing, maps:get(filename:join(Dir, "missing.log"), Files))
    after
        gen_server:stop(P),
        unregister(collect_nginx_test_sink)
    end.

%% The three kinds of attack records as OCSF: valid, on the firewall component.
ocsf_test() ->
    {ok, R} = collect_nginx:line_record(string:trim(line("198.18.72.22", "/.env", 404)), <<"srv1">>),
    {ok, Web} = ocsf:from_record(R),
    #{<<"class_uid">> := 4001, <<"activity_id">> := 6, <<"url">> := #{<<"path">> := <<"/.env">>},
      <<"status_code">> := <<"404">>, <<"unmapped">> := #{<<"http">> := #{<<"status">> := 404}}} = Web,
    Journal = fun(Ident, Msg) ->
                  {ok, E} = ocsf:from_record(collect_journald:record(
                      #{<<"SYSLOG_IDENTIFIER">> => Ident, <<"MESSAGE">> => Msg, <<"_HOSTNAME">> => <<"srv1">>,
                        <<"__REALTIME_TIMESTAMP">> => <<"1798063708000000">>, <<"__CURSOR">> => <<"s=c;i=1">>})),
                  E
              end,
    Vpn = Journal(<<"openvpn">>, <<"TLS Error: cannot locate HMAC in incoming packet from [AF_INET]198.18.31.104:52296">>),
    #{<<"class_uid">> := 3002, <<"status_id">> := 2, <<"src_endpoint">> := #{<<"ip">> := <<"198.18.31.104">>}} = Vpn,
    Drop = Journal(<<"kernel">>, <<"antodon-drop: IN=eth0 OUT= MAC=x SRC=198.18.10.80 DST=192.0.2.10 LEN=44 PROTO=TCP SPT=40000 DPT=3389">>),
    #{<<"class_uid">> := 4001, <<"activity_id">> := 5, <<"dst_endpoint">> := #{<<"port">> := 3389}} = Drop,
    [begin
         ?assertEqual(<<"firewall">>, ocsf:component(E)),
         ?assertEqual(ok, ocsf_validate:validate(E))
     end || E <- [Web, Vpn, Drop]].
