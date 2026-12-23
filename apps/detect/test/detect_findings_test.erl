%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_findings_test.erl — hits become findings: one per detection and
%% entity, occurrences counted, an OCSF Detection Finding in the store.
-module(detect_findings_test).
-include_lib("eunit/include/eunit.hrl").

-define(BRUTE, #{id => <<"antodon-ssh-brute-force">>, title => <<"SSH brute force">>, level => <<"high">>,
                 description => <<"Many failed SSH logons from one address">>,
                 tags => [<<"attack.credential_access">>, <<"attack.t1110.001">>, <<"attack.t1110">>]}).

ev(Ip, Msg) ->
    #{<<"class_uid">> => 3002, <<"activity_id">> => 1, <<"status_id">> => 2, <<"time">> => 1_792_900_000_000,
      <<"src_endpoint">> => #{<<"ip">> => Ip}, <<"user">> => #{<<"name">> => <<"root">>}, <<"message">> => Msg,
      <<"metadata">> => #{<<"uid">> => <<"abc">>}, <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => <<"ssh">>}}}.

finding_test() ->
    Hit = #{kind => correlation, group => #{<<"src_endpoint.ip">> => <<"203.0.113.50">>}, count => 20,
            events => [ev(<<"203.0.113.50">>, <<"Failed password for root">>)]},
    F = detect_findings:finding(?BRUTE, Hit),
    ?assertMatch(#{instance := <<"ssh">>, key := <<"finding:antodon-ssh-brute-force|src_endpoint.ip=203.0.113.50">>,
                   severity_id := 4, confidence := 80, entity := <<"src_endpoint.ip=203.0.113.50">>,
                   attack := #{techniques := [<<"T1110.001">>, <<"T1110">>], tactics := [<<"credential_access">>]},
                   detection := #{kind := correlation, level := <<"high">>},
                   evidence := [#{<<"src_ip">> := <<"203.0.113.50">>, <<"user">> := <<"root">>, <<"uid">> := <<"abc">>}]}, F).

severity_test() ->
    ?assertEqual(4, detect_findings:severity(<<"high">>, #{})),
    ?assertEqual(5, detect_findings:severity(<<"high">>, #{<<"exposure">> => <<"internet">>})),
    ?assertEqual(5, detect_findings:severity(<<"critical">>, #{<<"exposure">> => <<"internet">>, <<"criticality">> => 1})),
    ?assertEqual(1, detect_findings:severity(<<"informational">>, #{<<"criticality">> => 4})),
    ?assertEqual(2, detect_findings:severity(<<"medium">>, #{<<"criticality">> => 4})).

entity_test() ->
    ?assertEqual(<<"203.0.113.9">>, detect_findings:entity(#{kind => match, event => ev(<<"203.0.113.9">>, <<"x">>)})),
    ?assertEqual(<<"evil.example">>, detect_findings:entity(#{kind => ioc, indicator => #{value => <<"evil.example">>}})),
    ?assertEqual(<<"/tmp/x">>, detect_findings:entity(#{kind => match, event => #{<<"process">> => #{<<"file">> => #{<<"path">> => <<"/tmp/x">>}}}})),
    ?assertEqual(<<"-">>, detect_findings:entity(#{kind => match, event => #{}})).

ocsf_finding_valid_test() ->
    F = (detect_findings:finding(?BRUTE, #{kind => match, event => ev(<<"203.0.113.50">>, <<"Failed">>)}))#{uid => <<"alert_1">>},
    [?assertEqual(ok, ocsf_validate:validate(ocsf_finding:event(A, F))) || A <- [create, update, close]],
    #{<<"finding_info">> := #{<<"attacks">> := [#{<<"technique">> := #{<<"uid">> := <<"T1110.001">>},
                                                  <<"tactics">> := [#{<<"name">> := <<"Credential Access">>, <<"uid">> := <<"TA0006">>}]} | _]}} =
        ocsf_finding:event(create, F).

end_to_end_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [fun occurrences_and_store/0] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/findings_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_STATS_DIR", "stats"}, {"ANTODON_EVENTS_DIR", "events"},
                                                          {"AGENTS_PROFILES_DIR", "profiles"}]],
    ok = evstore:init_counters(),
    [catch gen_server:stop(N) || N <- [eagent_monitor, evstore_writer, evstore_index], whereis(N) =/= undefined],
    {ok, I} = evstore_index:start_link(filename:join(Dir, "events")), unlink(I),
    {ok, W} = evstore_writer:start_link(filename:join(Dir, "events")), unlink(W),
    {ok, M} = eagent_monitor:start_link(), unlink(M),
    Dir.

cleanup(Dir) ->
    [catch gen_server:stop(N) || N <- [eagent_monitor, evstore_writer, evstore_index]],
    [os:unsetenv(V) || V <- ["AGENTS_STATS_DIR", "ANTODON_EVENTS_DIR", "AGENTS_PROFILES_DIR"]],
    file:del_dir_r(Dir).

occurrences_and_store() ->
    Hit = fun(Ip) -> #{kind => correlation, group => #{<<"src_endpoint.ip">> => Ip}, count => 20,
                       events => [ev(Ip, <<"Failed password for root">>)]} end,
    %% the attacker three times, another address once
    [ok = detect_findings:on_hit(?BRUTE, Hit(<<"203.0.113.50">>)) || _ <- lists:seq(1, 3)],
    ok = detect_findings:on_hit(?BRUTE, Hit(<<"198.51.100.9">>)),
    Alerts = eagent_monitor:alerts(#{instance => <<"ssh">>}),
    ?assertEqual(2, length(Alerts)),
    [A] = [X || #{data := #{entity := <<"src_endpoint.ip=203.0.113.50">>}} = X <- Alerts],
    ?assertMatch(#{kind := finding, status := <<"open">>, occurrences := 3, severity_id := 4,
                   title := <<"SSH brute force">>}, A),
    ?assertEqual(3, length(maps:get(evidence, A))),
    %% the store holds an OCSF Detection Finding (Create) for each
    ok = evstore:seal(),
    {ok, #{events := Es}} = evstore:query(#{class_uid => 2004, from => 0, to => os:system_time(millisecond) + 1000}, #{}),
    ?assertEqual(2, length(Es)),
    [?assertEqual(ok, ocsf_validate:validate(E)) || #{event := E} <- Es],
    Uids = lists:sort([U || #{event := #{<<"finding_info">> := #{<<"uid">> := U}, <<"activity_id">> := 1}} <- Es]),
    ?assertEqual(lists:sort([maps:get(id, X) || X <- Alerts]), Uids).
