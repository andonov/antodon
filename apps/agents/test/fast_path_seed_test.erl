%% fast_path_seed_test.erl — shipped procedures (seeds): installed trusted,
%% answer without a model, versioned, and what the owner decided stays.
%%
%% Real procedure_store, device_profiles, device_metrics, agent_tools and
%% eagent_stats in a temp dir; no model and no embeddings (exact match).
-module(fast_path_seed_test).
-include_lib("eunit/include/eunit.hrl").

-define(INST, <<"ssh">>).
-define(PROFILE, #{<<"id">> => ?INST, <<"name">> => <<"SSH server">>, <<"kind">> => <<"software">>,
                   <<"metrics">> => [#{<<"name">> => <<"auth_failed_per_min">>, <<"min">> => 0,
                                       <<"max">> => 10}]}).
-define(ASK, <<"Failed SSH logins now?">>).
-define(STEPS, [#{<<"tool">> => <<"device_metrics">>,
                  <<"args">> => #{<<"operation">> => <<"summary">>, <<"device">> => ?INST,
                                  <<"metric">> => <<"auth_failed_per_min">>}}]).

seed_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [
        {"a seed goes in trusted and answers without a model", fun installs_and_answers/0},
        {"seeding the same version again keeps it",           fun same_version_kept/0},
        {"a newer version replaces the steps, restarts the record", fun newer_version_updates/0},
        {"an older version never replaces a newer one",       fun no_downgrade/0},
        {"a status the owner set survives an upgrade",       fun owner_status_kept/0},
        {"a seed the owner retired is never brought back",   fun owner_retired_stays/0},
        {"a seed retired by its outcomes comes back with a new version", fun auto_retired_returns/0},
        {"invalid seeds are skipped with the reason",        fun invalid_skipped/0},
        {"where the owner approves procedures, a seed waits", fun waits_for_approval/0},
        {"a learned duplicate merges into the seed",          fun duplicate_merges_into_seed/0},
        {"seeds stay out of the learning speed figures",     fun stats_count_seeds/0},
        %% Antodon's, with the template path (eAgent PR #148)
        {"without a model an abnormal seed replay uses the seed's explanation", fun seed_explains/0}
     ] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/seed_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"},
                                                          {"AGENTS_METRICS_DIR", "metrics"},
                                                          {"AGENTS_PROCEDURES_DIR", "procedures"},
                                                          {"AGENTS_STATS_DIR", "stats"}]],
    [os:unsetenv(V) || V <- ["EMBEDDINGS_BASE_URL", "EMBEDDINGS_MODEL", "VLLM_BASE_URL", "ANTODON_MODEL_URL"]],
    Pids = [start(M) || M <- [agent_tools, procedure_store, device_metrics, device_profiles, eagent_stats]],
    {ok, _} = device_profiles:put_profile(?PROFILE),
    {ok, _} = device_metrics:record(?INST, #{<<"auth_failed_per_min">> => 2}, undefined),
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_METRICS_DIR", "AGENTS_PROCEDURES_DIR", "AGENTS_STATS_DIR"]],
    file:del_dir_r(Dir).

installs_and_answers() ->
    {ok, #{seeded := [Id], updated := [], kept := [], skipped := []}} = fast_path:seed(?INST, [seed(1)]),
    ?assertEqual(Id, fast_path:seed_proc_id(?INST, <<"ssh.failed_logins">>)),
    {ok, P} = procedure_store:get(Id),
    ?assertMatch(#{<<"status">> := <<"committed">>, <<"seed_version">> := 1, <<"model_runs">> := 0,
                   <<"source">> := <<"template:ssh@1">>, <<"reason">> := <<"shipped with template:ssh@1">>}, P),
    %% answered on the fast path; the model is never asked
    {ok, R} = eagent_pipeline:run(?INST, ?ASK, #{deep => fun(_) -> error(model_asked) end}),
    ?assertMatch(#{path := fast, procedure := Id}, R),
    ?assertNotEqual(nomatch, binary:match(maps:get(reply, R), <<"auth_failed_per_min: 2 now">>)).

same_version_kept() ->
    Id = fast_path:seed_proc_id(?INST, <<"ssh.failed_logins">>),
    {ok, #{uses := Uses}} = maps_get(Id),
    ?assert(Uses >= 1),
    {ok, #{kept := [Id], seeded := [], updated := []}} = fast_path:seed(?INST, [seed(1)]),
    {ok, #{uses := Uses}} = maps_get(Id).

newer_version_updates() ->
    Id = fast_path:seed_proc_id(?INST, <<"ssh.failed_logins">>),
    {ok, #{<<"created_at">> := Created}} = procedure_store:get(Id),
    V2 = (seed(2))#{<<"steps">> => ?STEPS ++ [#{<<"tool">> => <<"device_metrics">>,
                                                <<"args">> => #{<<"operation">> => <<"list_metrics">>,
                                                                <<"device">> => ?INST}}]},
    {ok, #{updated := [Id]}} = fast_path:seed(?INST, [V2]),
    {ok, P} = procedure_store:get(Id),
    ?assertMatch(#{<<"seed_version">> := 2, <<"status">> := <<"committed">>, <<"uses">> := 0,
                   <<"created_at">> := Created}, P),
    ?assertEqual(2, length(maps:get(<<"steps">>, P))).

no_downgrade() ->
    Id = fast_path:seed_proc_id(?INST, <<"ssh.failed_logins">>),
    {ok, #{kept := [Id]}} = fast_path:seed(?INST, [seed(1)]),
    {ok, #{<<"seed_version">> := 2}} = procedure_store:get(Id).

owner_status_kept() ->
    Id = fast_path:seed_proc_id(?INST, <<"ssh.failed_logins">>),
    {ok, _} = fast_path:set_status(Id, <<"progenitor">>),
    {ok, #{updated := [Id]}} = fast_path:seed(?INST, [seed(3)]),
    {ok, #{<<"seed_version">> := 3, <<"status">> := <<"progenitor">>, <<"status_by">> := <<"owner">>}} =
        procedure_store:get(Id),
    {ok, _} = fast_path:set_status(Id, <<"committed">>).

owner_retired_stays() ->
    Id = fast_path:seed_proc_id(?INST, <<"ssh.failed_logins">>),
    {ok, _} = fast_path:set_status(Id, <<"retired">>),
    {ok, #{skipped := [{Id, retired_by_owner}]}} = fast_path:seed(?INST, [seed(4)]),
    {ok, #{<<"status">> := <<"retired">>, <<"seed_version">> := 3}} = procedure_store:get(Id),
    %% the same version again: kept as it is, still retired
    {ok, #{kept := [Id]}} = fast_path:seed(?INST, [seed(3)]),
    {ok, #{<<"status">> := <<"retired">>}} = procedure_store:get(Id).

auto_retired_returns() ->
    Seed = (seed(1))#{<<"seed_id">> => <<"ssh.other">>, <<"example">> => <<"SSH logins over the last hour?">>},
    {ok, #{seeded := [Id]}} = fast_path:seed(?INST, [Seed]),
    %% apoptosis: retired by its outcomes, not by the owner
    _ = procedure_store:update(Id, fun(P) -> P#{<<"status">> => <<"retired">>,
                                                 <<"reason">> => <<"fast run failed">>} end),
    {ok, #{updated := [Id]}} = fast_path:seed(?INST, [Seed#{<<"version">> => 2}]),
    {ok, #{<<"status">> := <<"committed">>, <<"seed_version">> := 2}} = procedure_store:get(Id).

invalid_skipped() ->
    Write = (seed(1))#{<<"seed_id">> => <<"ssh.restart">>,
                       <<"steps">> => [#{<<"tool">> => <<"device_api">>,
                                         <<"args">> => #{<<"method">> => <<"POST">>, <<"path">> => <<"/restart">>}}]},
    {ok, #{skipped := Skipped, seeded := []}} =
        fast_path:seed(?INST, [Write,
                               (seed(1))#{<<"seed_id">> => <<"Bad Id">>},
                               (seed(1))#{<<"seed_id">> => <<"ssh.nosteps">>, <<"steps">> => []},
                               (seed(1))#{<<"seed_id">> => <<"ssh.status">>, <<"status">> => <<"mature">>},
                               (seed(0))#{<<"seed_id">> => <<"ssh.v0">>},
                               #{<<"what">> => <<"not a seed">>}]),
    ?assertMatch([{<<"ssh.restart">>, {steps_not_read_only, [<<"device_api">>]}},
                  {<<"Bad Id">>, invalid_seed_id},
                  {<<"ssh.nosteps">>, no_steps},
                  {<<"ssh.status">>, invalid_status},
                  {<<"ssh.v0">>, invalid_seed},
                  {<<"?">>, invalid_seed}], Skipped).

waits_for_approval() ->
    Owned = maps:merge(?PROFILE, #{<<"id">> => <<"ssh-owned">>, <<"owner">> => #{<<"name">> => <<"Ops">>},
                                   <<"approval">> => #{<<"procedures">> => true}}),
    {ok, _} = device_profiles:put_profile(Owned),
    {ok, #{seeded := [Id]}} = fast_path:seed(<<"ssh-owned">>, [seed(1)]),
    {ok, #{<<"status">> := <<"awaiting_approval">>}} = procedure_store:get(Id).

duplicate_merges_into_seed() ->
    Seed = (seed(1))#{<<"seed_id">> => <<"ssh.dup">>, <<"example">> => <<"How many failed logins?">>},
    %% a learned procedure for the same request with the same steps, older and mature
    Learned = #{<<"id">> => <<"proc_learned">>, <<"instance">> => ?INST, <<"example">> => <<"How many failed logins?">>,
                <<"norm">> => fast_path:normalise(<<"How many failed logins?">>), <<"kind">> => <<"steps">>,
                <<"steps">> => ?STEPS, <<"slots">> => [], <<"answer">> => null, <<"status">> => <<"mature">>,
                <<"source_traces">> => [], <<"fast_traces">> => [], <<"model_runs">> => 3, <<"uses">> => 12,
                <<"created_at">> => 1, <<"updated_at">> => 1},
    ok = procedure_store:put_procedure(Learned),
    {ok, #{seeded := [Id]}} = fast_path:seed(?INST, [Seed]),
    ?assertEqual(not_found, procedure_store:get(<<"proc_learned">>)),
    {ok, #{<<"uses">> := 12, <<"model_runs">> := 3, <<"merged">> := 1}} = procedure_store:get(Id).

%% -- helpers -------------------------------------------------------------------

seed(Version) ->
    #{<<"seed_id">> => <<"ssh.failed_logins">>, <<"version">> => Version, <<"example">> => ?ASK,
      <<"steps">> => ?STEPS, <<"source">> => <<"template:ssh@1">>}.

maps_get(Id) ->
    case procedure_store:get(Id) of
        {ok, #{<<"uses">> := U}} -> {ok, #{uses => U}};
        Other -> Other
    end.

start(M) ->
    case whereis(M) of
        undefined -> ok;
        Old -> catch gen_server:stop(Old)
    end,
    {ok, Pid} = case M of
        agent_tools -> agent_tools:start_link(#{});
        _ -> M:start_link()
    end,
    unlink(Pid),
    Pid.

stats_count_seeds() ->
    _ = sys:get_state(eagent_stats),
    #{learning := #{procedures := #{seeded := Seeded}, model_runs_to_trusted := #{count := 0}}} =
        eagent_stats:summary(#{window_ms => 3_600_000, instance => ?INST}),
    ?assert(Seeded >= 3).

seed_explains() ->
    Seed = (seed(1))#{<<"seed_id">> => <<"ssh.burst">>, <<"example">> => <<"Is there a login burst?">>,
                      <<"explanations">> => #{<<"abnormal:auth_failed_per_min">> =>
                          <<"{value} failed logins per minute on {name}: likely password guessing.{readings}">>}},
    {ok, #{seeded := [Id]}} = fast_path:seed(?INST, [Seed]),
    {ok, _} = device_metrics:record(?INST, #{<<"auth_failed_per_min">> => 42}, undefined),
    try
        {ok, R} = eagent_pipeline:run(?INST, <<"Is there a login burst?">>,
                                      #{deep => fun(_) -> {error, {no_model, <<"not configured">>}} end}),
        #{path := template, procedure := Id, reply := Reply,
          template := #{key := <<"abnormal:auth_failed_per_min">>, source := procedure}} = R,
        ?assertMatch(<<"42 failed logins per minute on SSH server: likely password guessing.", _/binary>>, Reply),
        ?assertNotEqual(nomatch, binary:match(Reply, <<"auth_failed_per_min: 42 now">>))
    after
        {ok, _} = device_metrics:record(?INST, #{<<"auth_failed_per_min">> => 1}, undefined)
    end.
