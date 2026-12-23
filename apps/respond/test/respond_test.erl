%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% respond_test.erl — actions requested, approved or automatic, and run
%% through the real helper (dry-run backend); R0 W7.2.
-module(respond_test).
-include_lib("eunit/include/eunit.hrl").

%% -- pure -----------------------------------------------------------------------

validate_test() ->
    {ok, #{<<"ip">> := <<"203.0.113.9">>, <<"direction">> := <<"in">>, <<"ttl_s">> := 86400, <<"reason">> := <<>>}} =
        respond_actions:validate(<<"block_ip">>, #{<<"ip">> => <<"203.0.113.9">>}),
    {ok, #{<<"ip">> := <<"2001:db8::1">>}} = respond_actions:validate(<<"block_ip">>, #{<<"ip">> => <<"2001:DB8:0::1">>}),
    {ok, #{<<"direction">> := <<"both">>}} = respond_actions:validate(<<"unblock_ip">>, #{<<"ip">> => <<"203.0.113.9">>}),
    {error, <<"not an IP address", _/binary>>} = respond_actions:validate(<<"block_ip">>, #{<<"ip">> => <<"evil.example">>}),
    {error, <<"ttl_s must be", _/binary>>} = respond_actions:validate(<<"block_ip">>, #{<<"ip">> => <<"203.0.113.9">>, <<"ttl_s">> => 5}),
    {error, <<"direction must be", _/binary>>} = respond_actions:validate(<<"block_ip">>, #{<<"ip">> => <<"203.0.113.9">>, <<"direction">> => <<"up">>}),
    {error, <<"not an action Antodon can take: shell", _/binary>>} = respond_actions:get(<<"shell">>).

describe_test() ->
    {ok, P} = respond_actions:validate(<<"block_ip">>, #{<<"ip">> => <<"203.0.113.9">>, <<"ttl_s">> => 7200}),
    ?assertEqual(#{target => <<"203.0.113.9">>,
                   effect => <<"Drop traffic from 203.0.113.9 in Antodon's own firewall table for 2 hours">>,
                   rollback => <<"The block ends by itself after 2 hours; unblock_ip 203.0.113.9 ends it at once">>},
                 respond_actions:describe(<<"block_ip">>, P)).

policy_test() ->
    {ok, B} = respond_actions:get(<<"block_ip">>),
    Auto = #{<<"response_policy">> => #{<<"automatic">> => [<<"block_ip">>]}},
    ?assertMatch({run, _}, respond_policy:decide(<<"ssh">>, B, owner, #{})),
    ?assertMatch({approval, _}, respond_policy:decide(<<"ssh">>, B, agent, #{})),
    ?assertMatch({approval, _}, respond_policy:decide(<<"ssh">>, B, detect, #{<<"response_policy">> => #{<<"automatic">> => []}})),
    ?assertMatch({run, _}, respond_policy:decide(<<"ssh">>, B, detect, Auto)),
    ?assertMatch({approval, _}, respond_policy:decide(<<"ssh">>, B#{tier := t2}, detect, Auto)).

%% -- with the helper, approvals and profiles --------------------------------------------

flow_test_() ->
    case respond_helper_test:start_helper_available() of
        false -> {"antodon-helper not built (make helper): skipped", []};
        true -> {setup, fun setup/0, fun cleanup/1, fun(_) -> [
                    {"an agent's block waits, the owner approves, it runs", fun approved/0},
                    {"rejected: it never runs", fun rejected/0},
                    {"automatic for the component: it runs at once", fun automatic/0},
                    {"the owner's own block runs; the helper's refusal is the outcome", fun owner_and_refusal/0},
                    {"agent tools: request_action and firewall_state", fun tools/0},
                    {"rate guard: past the limit automation pauses, a finding, resume", fun rate_guard/0},
                    {"kill switch: automatic actions wait, rollback, kept across restarts", fun kill_switch/0},
                    {"verification: failed logons after the block, or none", fun verify/0},
                    {"the audit log has it all, and its chain holds", fun audit/0}
                ] end}
    end.

setup() ->
    %% Antodon's tools, approval kind and profile sections (antodon_ext, eAgent 0.6.0)
    ok = eagent_ext:register(antodon_ext),
    Ctx = respond_helper_test:start_helper("rs"),
    Dir = maps:get(dir, Ctx),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"},
                                                          {"AGENTS_PROCEDURES_DIR", "procedures"},
                                                          {"AGENTS_STATS_DIR", "stats"}]],
    case whereis(audit_log) of undefined -> ok; OldA -> gen_server:stop(OldA) end,
    {ok, AuditPid} = audit_log:start_link(#{dir => filename:join(Dir, "audit")}), unlink(AuditPid),
    Pids = [begin
                case whereis(M) of undefined -> ok; Old -> gen_server:stop(Old) end,
                {ok, P} = case M of agent_tools -> agent_tools:start_link(#{}); _ -> M:start_link() end,
                unlink(P), P
            end || M <- [agent_tools, procedure_store, device_profiles, eagent_approvals, eagent_monitor]],
    os:putenv("ANTODON_EVENTS_DIR", filename:join(Dir, "events")),
    ok = evstore:init_counters(),
    Store = [begin
                 case whereis(M) of undefined -> ok; Old -> gen_server:stop(Old) end,
                 {ok, P} = M:start_link(filename:join(Dir, "events")), unlink(P), P
             end || M <- [evstore_index, evstore_writer]],
    Respond = [begin
                   case whereis(M) of undefined -> ok; Old -> gen_server:stop(Old) end,
                   {ok, P} = M:start_link(Opts), unlink(P), P
               end || {M, Opts} <- [{respond_guard, #{dir => Dir, max_automatic_per_hour => 3}},
                                    {respond_verify, #{verify_after_ms => 1500}}]],
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"ssh">>, <<"name">> => <<"OpenSSH server">>,
                                            <<"owner">> => #{<<"name">> => <<"Anto">>}}),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"ssh-auto">>, <<"name">> => <<"OpenSSH, automatic blocks">>,
                                            <<"owner">> => #{<<"name">> => <<"Anto">>},
                                            <<"response_policy">> => #{<<"automatic">> => [<<"block_ip">>]}}),
    Ctx#{pids => [AuditPid | Pids] ++ Store ++ Respond}.

cleanup(#{pids := Pids} = Ctx) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_PROCEDURES_DIR", "AGENTS_STATS_DIR", "ANTODON_EVENTS_DIR"]],
    respond_helper_test:stop_helper(Ctx).

block(Inst, Ip, Origin) ->
    respond:request(#{instance => Inst, action => <<"block_ip">>, origin => Origin,
                      params => #{<<"ip">> => Ip, <<"ttl_s">> => 7200}, reason => <<"SSH brute force">>,
                      finding => <<"alert_x">>}).

blocked() ->
    {ok, #{<<"blocks">> := Bs}} = respond_helper:firewall_state(),
    lists:sort([Ip || #{<<"ip">> := Ip} <- Bs]).

approved() ->
    {ok, #{status := pending, approval := Id, expires_at := Exp}} = block(<<"ssh">>, <<"203.0.113.10">>, agent),
    ?assert(is_integer(Exp)),
    ?assertNot(lists:member(<<"203.0.113.10">>, blocked())),
    %% asked again while pending: the same approval, not a second one
    {ok, #{approval := Id}} = block(<<"ssh">>, <<"203.0.113.10">>, agent),
    {ok, A} = eagent_approvals:get(Id),
    ?assertMatch(#{kind := <<"action">>, status := <<"pending">>,
                   %% the component and the details go in the action (eAgent 0.6.0 hands
                   %% an extension's kind only the action)
                   action := #{<<"name">> := <<"block_ip">>, <<"params">> := #{<<"ip">> := <<"203.0.113.10">>},
                               <<"instance">> := <<"ssh">>,
                               <<"details">> := #{tier := t1, target := <<"203.0.113.10">>, reason := <<"SSH brute force">>,
                                                  finding := <<"alert_x">>,
                                                  rollback := <<"The block ends by itself after 2 hours", _/binary>>}},
                   expires_at := Exp} when is_integer(Exp), A),
    ?assertMatch(<<"Drop traffic from 203.0.113.10 in Antodon's own firewall table for 2 hours — SSH brute force"/utf8>>,
                 maps:get(summary, A)),
    {ok, #{status := <<"executed">>, result := #{<<"ip">> := <<"203.0.113.10">>}}} =
        eagent_approvals:decide(Id, approve, <<"Anto">>, null),
    ?assert(lists:member(<<"203.0.113.10">>, blocked())).

rejected() ->
    {ok, #{status := pending, approval := Id}} = block(<<"ssh">>, <<"203.0.113.11">>, detect),
    {ok, #{status := <<"rejected">>}} = eagent_approvals:decide(Id, reject, <<"Anto">>, <<"a partner's scanner">>),
    ?assertNot(lists:member(<<"203.0.113.11">>, blocked())).

automatic() ->
    {ok, #{status := executed, result := #{<<"ttl_s">> := 7200}}} = block(<<"ssh-auto">>, <<"203.0.113.12">>, detect),
    ?assert(lists:member(<<"203.0.113.12">>, blocked())),
    %% only T1 actions listed: unblock is not automatic there
    {ok, #{status := pending}} = respond:request(#{instance => <<"ssh-auto">>, action => <<"unblock_ip">>, origin => agent,
                                                   params => #{<<"ip">> => <<"203.0.113.12">>}}).

owner_and_refusal() ->
    {ok, #{status := executed}} = block(<<"ssh">>, <<"203.0.113.13">>, owner),
    ?assert(lists:member(<<"203.0.113.13">>, blocked())),
    {ok, #{status := executed}} = respond:request(#{instance => <<"ssh">>, action => <<"unblock_ip">>, origin => owner,
                                                    params => #{<<"ip">> => <<"203.0.113.13">>}}),
    ?assertNot(lists:member(<<"203.0.113.13">>, blocked())),
    %% the helper refuses to lock the owner out, approved or not
    {ok, #{status := failed, error := <<"lockout", _/binary>>}} = block(<<"ssh">>, <<"127.0.0.1">>, owner),
    {ok, #{approval := Id}} = block(<<"ssh">>, <<"127.0.0.1">>, agent),
    {ok, #{status := <<"failed">>, result := <<"lockout", _/binary>>}} = eagent_approvals:decide(Id, approve, <<"Anto">>, null),
    {error, <<"not an IP address", _/binary>>} = block(<<"ssh">>, <<"not-an-ip">>, owner).

tools() ->
    put(eagent_agent_id, <<"profile-ssh">>),
    {ok, #{<<"status">> := <<"waiting for the owner's approval">>, <<"approval">> := <<"appr_", _/binary>>}} =
        agent_tools:execute_tool(request_action, #{<<"action">> => <<"block_ip">>, <<"ip">> => <<"203.0.113.14">>,
                                                   <<"hours">> => 2, <<"reason">> => <<"20 failed logons in a minute">>}),
    [#{action := #{<<"details">> := #{reason := <<"20 failed logons in a minute">>}, <<"params">> := #{<<"ttl_s">> := 7200}}}] =
        [A || #{action := #{<<"params">> := #{<<"ip">> := <<"203.0.113.14">>}}} = A <- eagent_approvals:list(#{instance => <<"ssh">>})],
    {error, <<"ttl_s must be", _/binary>>} =
        agent_tools:execute_tool(request_action, #{<<"action">> => <<"block_ip">>, <<"ip">> => <<"203.0.113.14">>,
                                                   <<"hours">> => 9999, <<"reason">> => <<"x">>}),
    {ok, #{<<"blocks">> := _}} = agent_tools:execute_tool(firewall_state, #{}),
    erase(eagent_agent_id),
    {error, <<"request_action is for a component's agent">>} =
        agent_tools:execute_tool(request_action, #{<<"action">> => <<"block_ip">>, <<"ip">> => <<"203.0.113.15">>,
                                                   <<"reason">> => <<"x">>}).

%% The profile keeps Antodon's fields, and refuses wrong ones.
profile_fields_test_() ->
    {setup, fun() ->
                Dir = filename:join(element(2, file:get_cwd()), "_build/test/rp" ++ integer_to_list(erlang:unique_integer([positive]))),
                os:putenv("AGENTS_PROFILES_DIR", Dir),
                [case whereis(M) of undefined -> ok; Old -> gen_server:stop(Old) end || M <- [agent_tools, device_profiles]],
                {ok, T} = agent_tools:start_link(#{}), unlink(T),
                {ok, P} = device_profiles:start_link(), unlink(P),
                Dir
            end,
     fun(Dir) -> [gen_server:stop(M) || M <- [device_profiles, agent_tools]], os:unsetenv("AGENTS_PROFILES_DIR"), file:del_dir_r(Dir) end,
     fun(_) -> ?_test(begin
         Base = #{<<"id">> => <<"web">>, <<"name">> => <<"nginx">>},
         {ok, _} = device_profiles:put_profile(Base#{<<"criticality">> => 1, <<"exposure">> => <<"internet">>,
                                                     <<"response_policy">> => #{<<"automatic">> => [<<"block_ip">>]}}),
         {ok, #{<<"criticality">> := 1, <<"exposure">> := <<"internet">>,
                <<"response_policy">> := #{<<"automatic">> := [<<"block_ip">>]}}} = device_profiles:get_profile(<<"web">>),
         {error, {invalid, <<"criticality">>, _}} = device_profiles:put_profile(Base#{<<"criticality">> => 9}),
         {error, {invalid, <<"exposure">>, _}} = device_profiles:put_profile(Base#{<<"exposure">> => <<"dmz">>}),
         {error, {invalid, <<"response_policy">>, _}} =
             device_profiles:put_profile(Base#{<<"response_policy">> => #{<<"automatic">> => [<<"rm -rf">>]}}),
         {error, {invalid, <<"response_policy">>, _}} =
             device_profiles:put_profile(Base#{<<"response_policy">> => #{<<"auto">> => []}}),
         %% and a finding on an exposed, critical component is more severe
         5 = detect_findings:severity(<<"medium">>, element(2, device_profiles:get_profile(<<"web">>)))
     end) end}.

rate_guard() ->
    {ok, _} = respond_guard:resume(<<"test">>),             %% automatic/0 used one
    [{ok, #{status := executed}} = block(<<"ssh-auto">>, <<"198.51.100.", (integer_to_binary(N))/binary>>, detect)
     || N <- lists:seq(1, 3)],
    {ok, #{status := pending, policy := <<"automation is paused: more than 3 automatic actions in an hour">>}} =
        block(<<"ssh-auto">>, <<"198.51.100.4">>, detect),
    #{paused := true, automatic_last_hour := 3} = respond_guard:status(),
    [#{kind := finding, title := <<"Automatic actions paused">>, severity_id := 4}] =
        [A || #{key := <<"respond:rate_guard">>} = A <- eagent_monitor:alerts(#{instance => <<"ssh-auto">>})],
    %% still paused for the next one; the owner's own actions run
    {ok, #{status := pending}} = block(<<"ssh-auto">>, <<"198.51.100.5">>, detect),
    {ok, #{status := executed}} = block(<<"ssh-auto">>, <<"198.51.100.6">>, owner),
    {ok, #{paused := false}} = respond_guard:resume(<<"Anto">>),
    {ok, #{status := executed}} = block(<<"ssh-auto">>, <<"198.51.100.7">>, detect).

kill_switch() ->
    {ok, _} = respond_guard:resume(<<"test">>),
    {ok, #{kill_switch := true, kill_switch_by := <<"Anto">>}} = respond_guard:kill_switch(on, #{by => <<"Anto">>}),
    {ok, #{status := pending, policy := <<"the kill switch is on", _/binary>>}} = block(<<"ssh-auto">>, <<"192.0.2.1">>, detect),
    {ok, #{status := executed}} = block(<<"ssh-auto">>, <<"192.0.2.2">>, owner),
    ?assert(blocked() =/= []),
    %% kept across a restart
    Dir = respond_guard_dir(),
    gen_server:stop(respond_guard),
    {ok, G} = respond_guard:start_link(#{dir => Dir, max_automatic_per_hour => 3}), unlink(G),
    #{kill_switch := true} = respond_guard:status(),
    %% a name beyond ASCII survives the restart too
    {ok, _} = respond_guard:kill_switch(on, #{by => <<"Антон"/utf8>>}),
    gen_server:stop(respond_guard),
    {ok, G2} = respond_guard:start_link(#{dir => Dir, max_automatic_per_hour => 3}), unlink(G2),
    #{kill_switch := true, kill_switch_by := <<"Антон"/utf8>>} = respond_guard:status(),
    {ok, #{rolled_back := Rolled}} = respond_guard:kill_switch(on, #{by => <<"Anto">>, rollback => true}),
    ?assert(lists:member(<<"192.0.2.2">>, Rolled)),
    ?assertEqual([], blocked()),
    {ok, #{kill_switch := false}} = respond_guard:kill_switch(off, #{by => <<"Anto">>}),
    {ok, #{status := executed}} = block(<<"ssh-auto">>, <<"192.0.2.3">>, detect).

respond_guard_dir() ->
    [D] = [filename:dirname(F) || F <- filelib:wildcard("_build/test/rs*/respond_guard.term")],
    D.

verify() ->
    {ok, _} = respond_guard:resume(<<"test">>),
    T0 = erlang:system_time(millisecond),
    Failed = fun(Ip, T) ->
                 #{<<"class_uid">> => 3002, <<"category_uid">> => 3, <<"activity_id">> => 1, <<"status_id">> => 2,
                   <<"severity_id">> => 1, <<"type_uid">> => 300201, <<"time">> => T, <<"message">> => <<"Failed password">>,
                   <<"src_endpoint">> => #{<<"ip">> => Ip}, <<"metadata">> => #{<<"version">> => <<"1.9.0">>,
                   <<"product">> => #{<<"name">> => <<"Antodon">>}},
                   <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => <<"ssh">>}}}
             end,
    %% 203.0.113.50 keeps failing after its block; 203.0.113.51 stops
    {ok, #{status := executed}} = block(<<"ssh">>, <<"203.0.113.50">>, owner),
    {ok, #{status := executed}} = block(<<"ssh">>, <<"203.0.113.51">>, owner),
    {ok, _} = evstore:append([Failed(<<"203.0.113.51">>, T0 - 1000), Failed(<<"203.0.113.50">>, T0 + 6000),
                         Failed(<<"203.0.113.50">>, T0 + 7000)]),
    ok = evstore:seal(),
    %% the check runs 1.5 s after each block (verify_after_ms): the events above
    %% are in by then even on a loaded host (at 100 ms, a load of 22 beat it)
    timer:sleep(2000),
    Recent = respond_verify:recent(),
    [#{outcome := not_effective, failed_attempts_after := 2}] = [O || #{ip := <<"203.0.113.50">>} = O <- Recent],
    [#{outcome := effective, failed_attempts_after := 0}] = [O || #{ip := <<"203.0.113.51">>} = O <- Recent],
    {unknown, _} = begin gen_server:stop(evstore_writer), respond_verify:check(<<"203.0.113.50">>, T0) end.

audit() ->
    Rs = audit_log:list(#{limit => 10000}),
    Actions = lists:usort([A || #{action := A} <- Rs]),
    [?assert({A, lists:member(A, Actions)} =:= {A, true}) || A <- [
        %% eAgent's profile.changed event: a profile made or changed (antodon_ext:event/1)
        <<"profile.changed">>, <<"approval.requested">>, <<"approval.decided">>, <<"action.executed">>,
        <<"action.failed">>, <<"automation.paused">>, <<"automation.resumed">>, <<"kill_switch.on">>,
        <<"kill_switch.rollback">>, <<"kill_switch.off">>]],
    %% who decided, who acted, on what
    [_ | _] = [R || #{action := <<"approval.decided">>, actor := <<"Anto">>, data := #{status := <<"executed">>}} = R <- Rs],
    [_ | _] = [R || #{action := <<"action.executed">>, actor := <<"antodon">>, object := <<"203.0.113.12">>,
                      data := #{origin := detect, instance := <<"ssh-auto">>}} = R <- Rs],
    [_ | _] = [R || #{action := <<"action.failed">>, object := <<"127.0.0.1">>} = R <- Rs],
    Dir = filename:join(respond_guard_dir(), "audit"),
    {ok, #{records := N}} = audit_verify:dir(Dir),
    ?assertEqual(length(Rs), N).
