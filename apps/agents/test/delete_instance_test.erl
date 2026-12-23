%%% delete_instance_test.erl — deleting an instance takes what belongs to
%%% it: procedures and metrics go, pending approvals are cancelled.
-module(delete_instance_test).
-include_lib("eunit/include/eunit.hrl").

delete_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [fun takes_everything/0] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/delete_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"},
                                                          {"AGENTS_PROCEDURES_DIR", "procedures"},
                                                          {"AGENTS_STATS_DIR", "stats"},
                                                          {"AGENTS_METRICS_DIR", "metrics"}]],
    Pids = [begin {ok, P} = F(), unlink(P), P end
            || F <- [fun() -> agent_tools:start_link(#{}) end, fun device_metrics:start_link/0,
                     fun procedure_store:start_link/0, fun device_profiles:start_link/0,
                     fun eagent_approvals:start_link/0]],
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_PROCEDURES_DIR", "AGENTS_STATS_DIR", "AGENTS_METRICS_DIR"]],
    file:del_dir_r(Dir).

takes_everything() ->
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"gone">>, <<"name">> => <<"Gone">>,
                                            <<"owner">> => #{<<"name">> => <<"O">>}}),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"stays">>, <<"name">> => <<"Stays">>}),
    {ok, #{stored := 2}} = device_metrics:record(<<"gone">>, #{<<"a">> => 1, <<"b">> => 2}, undefined),
    {ok, #{stored := 1}} = device_metrics:record(<<"stays">>, #{<<"a">> => 1}, undefined),
    Now = erlang:system_time(millisecond),
    ok = procedure_store:put_procedure(#{<<"id">> => <<"p1">>, <<"instance">> => <<"gone">>, <<"example">> => <<"q">>,
        <<"norm">> => <<"q">>, <<"kind">> => <<"answer">>, <<"steps">> => [], <<"answer">> => <<"a">>,
        <<"status">> => <<"progenitor">>, <<"source_traces">> => [], <<"fast_traces">> => [], <<"uses">> => 0,
        <<"model_runs">> => 1, <<"created_at">> => Now, <<"updated_at">> => Now}),
    {ok, #{id := AId}} = eagent_approvals:request(#{instance => <<"gone">>, kind => write,
                                                    action => #{<<"path">> => <<"/x">>}, summary => <<"POST /x">>}),
    ?assertEqual({ok, #{procedures => 1, samples => 2}}, device_profiles:delete_instance(<<"gone">>)),
    ?assertEqual({error, not_found}, device_profiles:get_profile(<<"gone">>)),
    ?assertMatch({ok, #{status := <<"cancelled">>}}, eagent_approvals:get(AId)),
    ?assertEqual([], procedure_store:list(<<"gone">>)),
    ?assertEqual([], device_metrics:list_metrics(<<"gone">>)),
    ?assertMatch([_], device_metrics:list_metrics(<<"stays">>)),                %% others untouched
    ?assertEqual({error, not_found}, device_profiles:delete_instance(<<"gone">>)).
