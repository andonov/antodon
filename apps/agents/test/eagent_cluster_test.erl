%%% eagent_cluster_test.erl — where work goes: the scores, the choice between
%%% nodes (this node wins near-ties), and everything local without a cluster.
-module(eagent_cluster_test).
-include_lib("eunit/include/eunit.hrl").

load(N, Over) ->
    maps:merge(#{node => N, url => <<"http://", (atom_to_binary(N))/binary>>, model => <<"m">>, up => true,
                 model_inflight => 0, model_slots => 4, jobs_running => 0, job_slots => 8, load1 => 0.0, cpus => 20,
                 mem_available_mb => 50000, instances => []}, Over).

model_pick_test() ->
    Me = node(),
    S = fun eagent_cluster:model_score/1,
    %% the same load: stay here
    ?assertEqual(local, eagent_cluster:pick(S, [load(Me, #{}), load(b@h, #{})])),
    %% one call more here than there is within the margin (1/4 of the slots): stay here
    ?assertEqual(local, eagent_cluster:pick(S, [load(Me, #{model_inflight => 1}), load(b@h, #{})])),
    %% busy here, free there: there
    ?assertMatch({remote, b@h, _}, eagent_cluster:pick(S, [load(Me, #{model_inflight => 4}), load(b@h, #{model_inflight => 1})])),
    %% the freest of several
    ?assertMatch({remote, c@h, _}, eagent_cluster:pick(S, [load(Me, #{model_inflight => 4}),
                                                           load(b@h, #{model_inflight => 3}), load(c@h, #{})])),
    %% no other node
    ?assertEqual(local, eagent_cluster:pick(S, [load(Me, #{model_inflight => 4})])).

node_score_test() ->
    Idle = eagent_cluster:node_score(load(a@h, #{})),
    ?assert(Idle < 0.01),
    %% jobs, model calls and CPU each count; little memory outweighs them all
    ?assert(eagent_cluster:node_score(load(a@h, #{jobs_running => 4})) > Idle),
    ?assert(eagent_cluster:node_score(load(a@h, #{load1 => 20.0})) >= 1.0),
    ?assert(eagent_cluster:node_score(load(a@h, #{mem_available_mb => 1000})) >= 10.0),
    ?assert(eagent_cluster:node_score(load(a@h, #{instances => lists:seq(1, 50)})) > Idle),
    ?assertMatch({remote, b@h, _}, eagent_cluster:pick(fun eagent_cluster:node_score/1,
                                                       [load(node(), #{mem_available_mb => 1000}), load(b@h, #{})])).

%% The node's model server may be shared; an instance's own server and the fallback model may not.
routable_test() ->
    os:putenv("VLLM_BASE_URL", "http://llm:8080/v1"),
    ?assert(eagent_cluster:routable(#{})),
    ?assert(eagent_cluster:routable(#{base_url => <<"http://llm:8080/v1/">>, api_key => <<"k">>})),
    ?assertNot(eagent_cluster:routable(#{base_url => <<"http://other:9000/v1">>})),
    ?assertNot(eagent_cluster:routable(#{fallback_only => true})).

%% Without EAGENT_CLUSTER (and without distribution) nothing is clustered.
alone_test() ->
    os:unsetenv("EAGENT_CLUSTER"),
    ?assertNot(eagent_cluster:enabled()),
    ?assertEqual(local, eagent_cluster:place()),
    ?assertEqual([], eagent_cluster:peer_profiles()).
