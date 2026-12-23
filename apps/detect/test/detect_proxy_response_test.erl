%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_proxy_response_test.erl — a web scan through Cloudflare opens its
%% finding but asks nothing (blocking Cloudflare would cut off every
%% visitor); the same scan from a direct address asks to block it.
-module(detect_proxy_response_test).
-include_lib("eunit/include/eunit.hrl").

proxy_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [fun scans/0] end}.

setup() ->
    File = filename:join(element(2, file:get_cwd()), "_build/test/proxies-resp.list"),
    ok = filelib:ensure_dir(File),
    ok = file:write_file(File, <<"162.158.0.0/15\n2606:4700::/32\n">>),
    application:set_env(detect, proxies_file, File),
    Mon = spawn(fun() -> receive stop -> ok end end),
    catch unregister(eagent_monitor),
    register(eagent_monitor, Mon),
    ok = meck:new(eagent_monitor, [non_strict, no_link]),
    meck:expect(eagent_monitor, raise, fun(_I, K, _F) -> {ok, #{id => K, occurrences => 1}} end),
    ok = meck:new(respond, [non_strict, no_link]),
    meck:expect(respond, request, fun(_) -> {ok, #{status => executed}} end),
    Mon.

cleanup(Mon) ->
    meck:unload([eagent_monitor, respond]),
    Mon ! stop,
    application:unset_env(detect, proxies_file).

rule() ->
    #{id => <<"antodon-perimeter-web-scan">>, title => <<"Web vulnerability scan">>, level => <<"high">>,
      response => #{action => <<"block_ip">>, hours => 24}, tags => []}.

hit(Ip) ->
    #{kind => correlation, group => #{<<"src_endpoint.ip">> => Ip}, count => 3,
      events => [#{<<"class_uid">> => 4001, <<"time">> => erlang:system_time(millisecond),
                   <<"src_endpoint">> => #{<<"ip">> => Ip}, <<"message">> => <<"GET /.env">>,
                   <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => <<"firewall">>}}}]}.

scans() ->
    ok = detect_findings:on_hit(rule(), hit(<<"162.158.60.132">>)),
    ok = detect_findings:on_hit(rule(), hit(<<"2606:4700::1">>)),
    %% findings, both; no request
    ?assertEqual(2, meck:num_calls(eagent_monitor, raise, '_')),
    ?assertEqual(0, meck:num_calls(respond, request, '_')),
    ok = detect_findings:on_hit(rule(), hit(<<"198.18.72.22">>)),
    [{_, {respond, request, [#{action := <<"block_ip">>, instance := <<"firewall">>,
                               params := #{<<"ip">> := <<"198.18.72.22">>, <<"ttl_s">> := 86400}}]}, _}] = meck:history(respond).
