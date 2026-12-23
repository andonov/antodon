%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
-module(detect_flows_test).
-include_lib("eunit/include/eunit.hrl").

flow_test() ->
    Login = fun(Ip) -> #{<<"class_uid">> => 3002, <<"status_id">> => 1, <<"time">> => 5,
                         <<"src_endpoint">> => #{<<"ip">> => Ip}, <<"user">> => #{<<"name">> => <<"anto">>}} end,
    #{dir := in, peer := <<"10.20.0.5">>, port := 22, user := <<"anto">>} = detect_flows:flow(Login(<<"10.20.0.5">>)),
    none = detect_flows:flow(Login(<<"203.0.113.5">>)),                    %% from the internet: not a flow
    none = detect_flows:flow((Login(<<"10.20.0.5">>))#{<<"status_id">> => 2}), %% a failure
    Out = #{<<"class_uid">> => 4001, <<"connection_info">> => #{<<"direction_id">> => 2},
            <<"dst_endpoint">> => #{<<"ip">> => <<"192.168.1.20">>, <<"port">> => 5432}},
    #{dir := out, peer := <<"192.168.1.20">>, port := 5432} = detect_flows:flow(Out),
    [?assert(detect_flows:internal(A)) || A <- [<<"10.1.2.3">>, <<"172.16.0.1">>, <<"192.168.0.1">>, <<"100.64.1.1">>, <<"fd00::1">>]],
    [?assertNot(detect_flows:internal(A)) || A <- [<<"127.0.0.1">>, <<"8.8.8.8">>, <<"172.32.0.1">>, <<"2001:db8::1">>, <<"x">>]].

server_test() ->
    case whereis(detect_flows) of undefined -> ok; Old -> gen_server:stop(Old) end,
    {ok, P} = detect_flows:start_link(), unlink(P),
    Now = erlang:system_time(millisecond),
    E = #{<<"class_uid">> => 3002, <<"status_id">> => 1, <<"time">> => Now,
          <<"src_endpoint">> => #{<<"ip">> => <<"10.0.0.9">>}, <<"user">> => #{<<"name">> => <<"anto">>}},
    [ok = detect_flows:observe(E) || _ <- [1, 2, 3]],
    [#{dir := in, peer := <<"10.0.0.9">>, n := 3, user := <<"anto">>}] = detect_flows:flows(),
    gen_server:stop(P).
