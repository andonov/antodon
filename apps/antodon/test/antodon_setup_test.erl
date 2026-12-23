%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_setup_test.erl — first start makes the six component agents;
%% later starts keep them current without undoing the owner's choices.
-module(antodon_setup_test).
-include_lib("eunit/include/eunit.hrl").

setup_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [
        {"first start: six agents with seeds, golden cases, dependencies", fun first/0},
        {"again: nothing changes", fun again/0},
        {"a newer template updates, keeping the owner's choices", fun upgrade/0},
        {"a component the owner deleted stays deleted", fun deleted/0},
        {"the owner's own agent of the same name is left alone", fun owners_own/0}
    ] end}.

setup() ->
    %% Antodon's tools, approval kind and profile sections (antodon_ext, eAgent 0.6.0)
    ok = eagent_ext:register(antodon_ext),
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/setup_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"}, {"AGENTS_METRICS_DIR", "metrics"},
                                                          {"AGENTS_PROCEDURES_DIR", "procedures"}, {"AGENTS_STATS_DIR", "stats"}]],
    Pids = [begin
                case whereis(M) of undefined -> ok; Old -> catch gen_server:stop(Old) end,
                {ok, P} = case M of agent_tools -> agent_tools:start_link(#{}); _ -> M:start_link() end,
                unlink(P), P
            end || M <- [agent_tools, procedure_store, device_metrics, device_profiles, eagent_stats, eagent_golden]],
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_METRICS_DIR", "AGENTS_PROCEDURES_DIR", "AGENTS_STATS_DIR"]],
    file:del_dir_r(Dir).

ids() -> antodon_templates:ids().

first() ->
    {ok, #{created := Created, failed := []}} = antodon_setup:run(),
    ?assertEqual(ids(), Created),
    {ok, #{<<"depends_on">> := [<<"firewall">>, <<"network">>], <<"template">> := <<"ssh@1">>,
           <<"exposure">> := <<"internet">>}} = device_profiles:get_profile(<<"ssh">>),
    {ok, #{<<"depends_on">> := [<<"os-linux">>]}} = device_profiles:get_profile(<<"accounts">>),
    %% the seeds are in, trusted
    Id = fast_path:seed_proc_id(<<"ssh">>, <<"ssh.routine_check">>),
    {ok, #{<<"status">> := <<"committed">>, <<"source">> := <<"template:ssh@1">>}} = procedure_store:get(Id),
    ?assert(length(eagent_golden:cases(<<"ssh">>)) >= 2),
    ?assert(filelib:is_regular(antodon_setup:state_file())).

again() ->
    {ok, #{current := Current, created := [], updated := []}} = antodon_setup:run(),
    ?assertEqual(ids(), Current).

upgrade() ->
    %% the owner's choices on ssh
    {ok, P} = device_profiles:get_profile(<<"ssh">>),
    Metrics = [case M of #{<<"name">> := <<"auth_failed_per_min">>} -> M#{<<"max">> => 30}; _ -> M end
               || M <- maps:get(<<"metrics">>, P)],
    {ok, _} = device_profiles:put_profile(P#{<<"criticality">> => 1, <<"owner">> => #{<<"name">> => <<"Anto">>},
                                             <<"response_policy">> => #{<<"automatic">> => [<<"block_ip">>]},
                                             <<"metrics">> => Metrics}),
    %% the package now ships ssh@2
    {ok, T1} = antodon_templates:get(<<"ssh">>),
    Prof1 = maps:get(<<"profile">>, T1),
    T2 = T1#{<<"version">> => 2,
             <<"profile">> => Prof1#{<<"description">> => <<"The SSH service, version 2 of its template.">>}},
    {ok, #{updated := [<<"ssh">>]}} = antodon_setup:run([T2]),
    {ok, P2} = device_profiles:get_profile(<<"ssh">>),
    ?assertMatch(#{<<"template">> := <<"ssh@2">>, <<"description">> := <<"The SSH service, version 2", _/binary>>,
                   <<"criticality">> := 1, <<"owner">> := #{<<"name">> := <<"Anto">>},
                   <<"response_policy">> := #{<<"automatic">> := [<<"block_ip">>]}}, P2),
    [#{<<"max">> := 30}] = [M || #{<<"name">> := <<"auth_failed_per_min">>} = M <- maps:get(<<"metrics">>, P2)],
    %% seed versions are per seed: an unchanged seed stays as it was, trusted
    {ok, #{<<"status">> := <<"committed">>, <<"seed_version">> := 1}} =
        procedure_store:get(fast_path:seed_proc_id(<<"ssh">>, <<"ssh.routine_check">>)),
    %% and an older package does not take it back to version 1
    {ok, #{left_alone := [<<"ssh">>]}} = antodon_setup:run([T1]).

deleted() ->
    ok = device_profiles:delete_profile(<<"packages">>),
    {ok, #{left_alone := Left}} = antodon_setup:run(),
    ?assert(lists:member(<<"packages">>, Left)),
    {error, not_found} = device_profiles:get_profile(<<"packages">>).

owners_own() ->
    {ok, P} = device_profiles:get_profile(<<"network">>),
    {ok, _} = device_profiles:put_profile(maps:remove(<<"template">>, P#{<<"description">> => <<"Mine">>})),
    {ok, #{left_alone := Left}} = antodon_setup:run(),
    ?assert(lists:member(<<"network">>, Left)),
    {ok, #{<<"description">> := <<"Mine">>}} = device_profiles:get_profile(<<"network">>).
