%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_templates_test.erl — the six shipped component templates hold
%% together: profiles valid, metrics = the component's signals, every
%% metric explained, seeds installable and answering without a model,
%% golden cases valid.
-module(antodon_templates_test).
-include_lib("eunit/include/eunit.hrl").

ids_test() ->
    ?assertEqual([<<"ssh">>, <<"accounts">>, <<"os-linux">>, <<"network">>, <<"firewall">>, <<"packages">>],
                 [Id || #{<<"id">> := Id} <- antodon_templates:all()]),
    {error, unknown_template} = antodon_templates:get(<<"nope">>).

%% Every signal detect_signals writes for a component is one of its
%% template's metrics, with a range, and nothing else.
metrics_are_the_signals_test() ->
    Signals = detect_signals:signals(),
    [begin
         Want = lists:sort([M || {C, M, _, _} <- Signals, C =:= Id]),
         Have = lists:sort([N || #{<<"name">> := N} <- maps:get(<<"metrics">>, P)]),
         ?assertEqual({Id, Want}, {Id, Have}),
         [?assert({Id, N, is_number(Lo) andalso is_number(Hi) andalso Lo =< Hi} =:= {Id, N, true})
          || #{<<"name">> := N, <<"min">> := Lo, <<"max">> := Hi} <- maps:get(<<"metrics">>, P)]
     end || #{<<"id">> := Id, <<"profile">> := P} <- antodon_templates:all()],
    %% and no signal belongs to a component without a template
    ?assertEqual([], [C || {C, _, _, _} <- Signals, not lists:member(C, antodon_templates:ids())]).

explanations_test() ->
    [begin
         E = maps:get(<<"explanations">>, P),
         [?assert({Id, N, maps:is_key(<<"abnormal:", N/binary>>, E)} =:= {Id, N, true})
          || #{<<"name">> := N} <- maps:get(<<"metrics">>, P)],
         %% every placeholder is one eagent_explain fills
         Known = [<<"name">>, <<"metric">>, <<"value">>, <<"unit">>, <<"range">>, <<"readings">>, <<"tool">>,
                  <<"message">>, <<"procedure">>, <<"known">>],
         [?assert({Id, K, V} =:= {Id, K, V} andalso lists:member(Var, Known))
          || {K, V} <- maps:to_list(E),
             {match, Vars} <- [re:run(V, <<"\\{([a-z_]+)\\}">>, [global, {capture, all_but_first, binary}])],
             [Var] <- Vars]
     end || #{<<"id">> := Id, <<"profile">> := P} <- antodon_templates:all()].

golden_test() ->
    [?assertMatch({Id, {ok, _}}, {Id, eagent_golden:validate(C)})
     || #{<<"id">> := Id} = T <- antodon_templates:all(), C <- antodon_templates:golden(T)].

%% -- with the agents' processes ---------------------------------------------------

installed_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [
        {"profiles are valid and install", fun profiles/0},
        {"seeds install, none skipped", fun seeds/0},
        {"routine checks answer from the seeds without a model", fun routine_checks/0},
        {"an attack-like value gets the template's explanation", fun explained/0}
    ] end}.

setup() ->
    %% Antodon's tools, approval kind and profile sections (antodon_ext, eAgent 0.6.0)
    ok = eagent_ext:register(antodon_ext),
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/tpl_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"}, {"AGENTS_METRICS_DIR", "metrics"},
                                                          {"AGENTS_PROCEDURES_DIR", "procedures"}, {"AGENTS_STATS_DIR", "stats"}]],
    [os:unsetenv(V) || V <- ["EMBEDDINGS_BASE_URL", "EMBEDDINGS_MODEL", "VLLM_BASE_URL", "ANTODON_MODEL_URL"]],
    Pids = [begin
                case whereis(M) of undefined -> ok; Old -> catch gen_server:stop(Old) end,
                {ok, P} = case M of agent_tools -> agent_tools:start_link(#{}); _ -> M:start_link() end,
                unlink(P), P
            end || M <- [agent_tools, procedure_store, device_metrics, device_profiles, eagent_stats]],
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_METRICS_DIR", "AGENTS_PROCEDURES_DIR", "AGENTS_STATS_DIR"]],
    file:del_dir_r(Dir).

profiles() ->
    [begin
         P = antodon_templates:profile(T),
         {ok, Saved} = device_profiles:put_profile(P),
         %% nothing the template sets is dropped by validation
         [?assertEqual({Id, K, maps:get(K, P)}, {Id, K, maps:get(K, Saved, missing)})
          || K <- [<<"criticality">>, <<"exposure">>, <<"response_policy">>, <<"explanations">>, <<"monitor">>,
                   <<"depends_on">>, <<"template">>, <<"instructions">>], maps:is_key(K, P)]
     end || #{<<"id">> := Id} = T <- antodon_templates:all()].

seeds() ->
    [begin
         Seeds = antodon_templates:seeds(T),
         {ok, #{seeded := Seeded, skipped := Skipped}} = fast_path:seed(Id, Seeds),
         ?assertEqual({Id, []}, {Id, Skipped}),
         ?assertEqual(length(Seeds), length(Seeded))
     end || #{<<"id">> := Id} = T <- antodon_templates:all()].

normal_values(P) ->
    maps:from_list([{N, Lo} || #{<<"name">> := N, <<"min">> := Lo} <- maps:get(<<"metrics">>, P)]).

routine_checks() ->
    [begin
         {ok, _} = device_metrics:record(Id, normal_values(P), undefined),
         [Check] = maps:get(<<"checks">>, maps:get(<<"monitor">>, P)),
         {ok, R} = eagent_pipeline:run(Id, Check, #{deep => fun(_) -> error(model_asked) end}),
         ?assertMatch({Id, #{path := fast}}, {Id, R}),
         [?assert({Id, N, binary:match(maps:get(reply, R), N) =/= nomatch} =:= {Id, N, true})
          || #{<<"name">> := N} <- maps:get(<<"metrics">>, P)]
     end || #{<<"id">> := Id, <<"profile">> := P} <- antodon_templates:all(), Id =/= <<"firewall">>].

explained() ->
    {ok, T} = antodon_templates:get(<<"ssh">>),
    P = maps:get(<<"profile">>, T),
    {ok, _} = device_metrics:record(<<"ssh">>, (normal_values(P))#{<<"auth_failed_per_min">> => 40}, undefined),
    %% no model configured: what the real deep step answers then
    {ok, R} = eagent_pipeline:run(<<"ssh">>, <<"routine security check of ssh">>,
                                  #{deep => fun(_) -> {error, {no_model, <<"not configured (ANTODON_MODEL_URL)">>}} end}),
    ?assertMatch(#{path := template}, R),
    Reply = maps:get(reply, R),
    ?assertNotEqual(nomatch, binary:match(Reply, <<"40 failed SSH logons in the last minute; normal is 0">>)),
    ?assertNotEqual(nomatch, binary:match(Reply, <<"PasswordAuthentication no">>)).
