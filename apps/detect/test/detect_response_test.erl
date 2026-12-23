%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_response_test.erl — a finding whose rule proposes a response asks
%% for it once, without a model: automatic where the component's policy
%% says so, an approval otherwise (R0 S1's missing link).
-module(detect_response_test).
-include_lib("eunit/include/eunit.hrl").

rule_field_test() ->
    Base = #{<<"id">> => <<"r">>, <<"title">> => <<"t">>, <<"logsource">> => #{<<"product">> => <<"linux">>},
             <<"detection">> => #{<<"s">> => #{<<"message">> => <<"x">>}, <<"condition">> => <<"s">>}},
    {ok, #{response := null}} = detect_sigma:compile(Base),
    {ok, #{response := #{action := <<"block_ip">>, hours := 24}}} =
        detect_sigma:compile(Base#{<<"x-antodon-response">> => #{<<"action">> => <<"block_ip">>}}),
    {error, <<"x-antodon-response: ", _/binary>>} =
        detect_sigma:compile(Base#{<<"x-antodon-response">> => #{<<"action">> => <<"kill_process">>}}),
    {error, <<"x-antodon-response.hours", _/binary>>} =
        detect_sigma:compile(Base#{<<"x-antodon-response">> => #{<<"action">> => <<"block_ip">>, <<"hours">> => 0}}),
    %% the shipped SSH correlations propose blocks
    {ok, Bin} = file:read_file(filename:join([code:priv_dir(detect), "rules", "antodon-r0.json"])),
    Proposing = lists:sort([Id || #{<<"id">> := Id, <<"x-antodon-response">> := _} <- json:decode(Bin)]),
    ?assertEqual([<<"antodon-r0-ssh-brute-force">>, <<"antodon-r0-ssh-password-spray">>,
                  <<"antodon-r0-ssh-success-after-brute-force">>], Proposing).

fresh_test() ->
    Now = 1_800_000_000_000,
    Ev = fun(T) -> #{<<"time">> => T} end,
    ?assert(detect_findings:fresh(#{events => [Ev(Now - 1000)]}, Now, 3_600_000)),
    %% the newest event counts
    ?assert(detect_findings:fresh(#{events => [Ev(Now - 9_000_000), Ev(Now - 60_000)]}, Now, 3_600_000)),
    ?assertNot(detect_findings:fresh(#{events => [Ev(Now - 3_600_001)]}, Now, 3_600_000)),
    ?assertNot(detect_findings:fresh(#{event => Ev(Now - 86_400_000)}, Now, 3_600_000)),
    %% no time: recent
    ?assert(detect_findings:fresh(#{events => [#{}]}, Now, 3_600_000)).

flow_test_() ->
    case respond_helper_test:start_helper_available() of
        false -> {"antodon-helper not built: skipped", []};
        true -> {setup, fun setup/0, fun cleanup/1, fun(_) -> [
                    {"automatic: the finding blocks its source", fun automatic/0},
                    {"default: an approval for the owner, linked to the finding", fun approval/0},
                    {"loopback: the helper refuses, the finding stays", fun refused/0},
                    {"an attack long over (a backlog): the finding opens, nothing is blocked", fun old_attack/0}
                ] end}
    end.

setup() ->
    %% Antodon's tools, approval kind and profile sections (antodon_ext, eAgent 0.6.0)
    ok = eagent_ext:register(antodon_ext),
    Ctx = respond_helper_test:start_helper("dr"),
    Dir = maps:get(dir, Ctx),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"}, {"AGENTS_PROCEDURES_DIR", "procedures"},
                                                          {"AGENTS_STATS_DIR", "stats"}]],
    Pids = [begin
                case whereis(M) of undefined -> ok; Old -> catch gen_server:stop(Old) end,
                {ok, P} = F(), unlink(P), P
            end || {M, F} <- [{agent_tools, fun() -> agent_tools:start_link(#{}) end},
                              {procedure_store, fun procedure_store:start_link/0},
                              {device_profiles, fun device_profiles:start_link/0},
                              {eagent_approvals, fun eagent_approvals:start_link/0},
                              {eagent_monitor, fun eagent_monitor:start_link/0},
                              {respond_guard, fun() -> respond_guard:start_link(#{dir => Dir}) end}]],
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"ssh">>, <<"name">> => <<"OpenSSH">>,
                                            <<"response_policy">> => #{<<"automatic">> => [<<"block_ip">>]}}),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"ssh2">>, <<"name">> => <<"OpenSSH, approvals">>}),
    Ctx#{pids => Pids}.

cleanup(#{pids := Pids} = Ctx) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_PROCEDURES_DIR", "AGENTS_STATS_DIR"]],
    respond_helper_test:stop_helper(Ctx).

rule() ->
    #{id => <<"antodon-r0-ssh-brute-force">>, title => <<"SSH brute force">>, level => <<"high">>,
      response => #{action => <<"block_ip">>, hours => 24}}.

hit(Comp, Ip) ->
    #{kind => correlation, group => #{<<"src_endpoint.ip">> => Ip}, count => 20,
      events => [#{<<"class_uid">> => 3002, <<"status_id">> => 2, <<"message">> => <<"Failed password">>,
                   <<"src_endpoint">> => #{<<"ip">> => Ip},
                   <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => Comp}}}]}.

blocked() ->
    {ok, #{<<"blocks">> := Bs}} = respond_helper:firewall_state(),
    [Ip || #{<<"ip">> := Ip} <- Bs].

automatic() ->
    ok = detect_findings:on_hit(rule(), hit(<<"ssh">>, <<"203.0.113.80">>)),
    ?assert(lists:member(<<"203.0.113.80">>, blocked())),
    %% the same finding again: one more occurrence, no second request
    ok = detect_findings:on_hit(rule(), hit(<<"ssh">>, <<"203.0.113.80">>)),
    [#{occurrences := 2}] = [A || #{data := #{entity := <<"src_endpoint.ip=203.0.113.80">>}} = A <- eagent_monitor:alerts(#{})],
    #{automatic_last_hour := 1} = respond_guard:status().

approval() ->
    ok = detect_findings:on_hit(rule(), hit(<<"ssh2">>, <<"203.0.113.81">>)),
    ?assertNot(lists:member(<<"203.0.113.81">>, blocked())),
    [#{id := FId}] = [A || #{data := #{entity := <<"src_endpoint.ip=203.0.113.81">>}} = A <- eagent_monitor:alerts(#{})],
    [#{kind := <<"action">>, action := #{<<"details">> := #{finding := FId, reason := <<"SSH brute force">>}}} = Ap] =
        eagent_approvals:list(#{instance => <<"ssh2">>}),
    {ok, #{status := <<"executed">>}} = eagent_approvals:decide(maps:get(id, Ap), approve, <<"Anto">>, null),
    ?assert(lists:member(<<"203.0.113.81">>, blocked())).

refused() ->
    ok = detect_findings:on_hit(rule(), hit(<<"ssh">>, <<"127.0.0.1">>)),
    ?assertNot(lists:member(<<"127.0.0.1">>, blocked())),
    [_] = [A || #{data := #{entity := <<"src_endpoint.ip=127.0.0.1">>}} = A <- eagent_monitor:alerts(#{})].

old_attack() ->
    Old = erlang:system_time(millisecond) - 3 * 86_400_000,
    #{events := [E]} = H = hit(<<"ssh">>, <<"203.0.113.82">>),
    ok = detect_findings:on_hit(rule(), H#{events := [E#{<<"time">> => Old}]}),
    ?assertNot(lists:member(<<"203.0.113.82">>, blocked())),
    [_] = [A || #{data := #{entity := <<"src_endpoint.ip=203.0.113.82">>}} = A <- eagent_monitor:alerts(#{})].
