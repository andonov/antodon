%%% eagent_templates_test.erl — a fleet from one template: placeholders,
%%% instances made in one call, the fleet view, and a procedure one member
%%% learned offered to the others.
-module(eagent_templates_test).
-include_lib("eunit/include/eunit.hrl").

-define(T, #{<<"description">> => <<"VM-300 vending machine">>,
             <<"profile">> => #{<<"name">> => <<"Vending machine {name}">>, <<"kind">> => <<"device">>,
                                <<"description">> => <<"VM-300 at {site}">>,
                                <<"metrics">> => [#{<<"name">> => <<"cabinet_temp_c">>, <<"min">> => 2, <<"max">> => 8}]}}).

fill_test() ->
    ?assertEqual({ok, #{<<"a">> => <<"x tu-1 y">>, <<"l">> => [<<"Plovdiv">>]}},
                 eagent_templates:fill(#{<<"a">> => <<"x {id} y">>, <<"l">> => [<<"{site}">>]},
                                       #{<<"id">> => <<"tu-1">>, <<"site">> => <<"Plovdiv">>})),
    ?assertEqual({error, {missing_vars, [<<"site">>]}}, eagent_templates:fill(#{<<"a">> => <<"{site}">>}, #{})).

fleet_test_() ->
    {setup, fun setup/0, fun cleanup/1, [fun fleet/0]}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/templates_" ++ integer_to_list(erlang:unique_integer([positive]))),
    [os:putenv(V, filename:join(Dir, S)) || {V, S} <- [{"AGENTS_PROFILES_DIR", "profiles"}, {"AGENTS_PROCEDURES_DIR", "procedures"},
                                                      {"AGENTS_STATS_DIR", "stats"}, {"AGENTS_METRICS_DIR", "metrics"}]],
    Pids = [begin {ok, P} = F(), unlink(P), P end
            || F <- [fun() -> agent_tools:start_link(#{}) end, fun device_metrics:start_link/0,
                     fun device_profiles:start_link/0, fun procedure_store:start_link/0,
                     fun eagent_templates:start_link/0]],
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_PROCEDURES_DIR", "AGENTS_STATS_DIR", "AGENTS_METRICS_DIR"]],
    file:del_dir_r(Dir).

fleet() ->
    %% a template must give a valid profile once filled
    ?assertMatch({error, {invalid, <<"profile.kind">>, _}},
                 eagent_templates:put_template(<<"tu-vm300">>, #{<<"profile">> => #{<<"name">> => <<"x">>, <<"kind">> => <<"robot">>}})),
    {ok, _} = eagent_templates:put_template(<<"tu-vm300">>, ?T),
    Ok = fun(_) -> ok end,
    {ok, [#{id := <<"tu-vm-01">>, status := created}, #{id := <<"tu-vm-02">>, status := created},
          #{id := <<"tu-vm-03">>, status := error, field := <<"vars">>}]} =
        eagent_templates:instantiate(<<"tu-vm300">>,
            [#{<<"id">> => <<"tu-vm-01">>, <<"vars">> => #{<<"name">> => <<"01">>, <<"site">> => <<"Plovdiv">>}},
             #{<<"id">> => <<"tu-vm-02">>, <<"vars">> => #{<<"site">> => <<"Sofia">>}},
             #{<<"id">> => <<"tu-vm-03">>}], Ok),
    {ok, #{<<"name">> := <<"Vending machine 01">>, <<"description">> := <<"VM-300 at Plovdiv">>,
           <<"template">> := <<"tu-vm300">>}} = device_profiles:get_profile(<<"tu-vm-01">>),
    {ok, #{<<"name">> := <<"Vending machine tu-vm-02">>}} = device_profiles:get_profile(<<"tu-vm-02">>),
    %% a client's limits apply to each instance
    Deny = fun(#{<<"id">> := I}) -> case I of <<"tu-", _/binary>> -> ok; _ -> {error, <<"id">>, <<"no">>} end end,
    {ok, [#{status := error, field := <<"id">>}]} =
        eagent_templates:instantiate(<<"tu-vm300">>, [#{<<"id">> => <<"ex-vm">>, <<"vars">> => #{<<"site">> => <<"x">>}}], Deny),
    %% the fleet
    {ok, _} = device_metrics:record(<<"tu-vm-01">>, #{<<"cabinet_temp_c">> => 5.1}, undefined),
    [#{id := <<"tu-vm-01">>, metrics := [#{metric := <<"cabinet_temp_c">>}]}, #{id := <<"tu-vm-02">>}] =
        lists:sort(fun(A, B) -> maps:get(id, A) =< maps:get(id, B) end, eagent_templates:fleet(<<"tu-vm300">>)),
    %% what tu-vm-01 learned is offered to tu-vm-02, for its own device
    Proc = #{<<"id">> => <<"p1">>, <<"instance">> => <<"tu-vm-01">>, <<"example">> => <<"Cabinet temperature?">>,
             <<"kind">> => <<"steps">>, <<"status">> => <<"committed">>,
             <<"steps">> => [#{<<"tool">> => <<"device_metrics">>,
                               <<"args">> => #{<<"device">> => <<"tu-vm-01">>, <<"metric">> => <<"cabinet_temp_c">>,
                                               <<"operation">> => <<"summary">>}}]},
    ?assertEqual([<<"tu-vm-02">>], eagent_templates:offer(Proc)),
    [#{<<"status">> := <<"progenitor">>, <<"from_sibling">> := <<"tu-vm-01">>,
       <<"steps">> := [#{<<"args">> := #{<<"device">> := <<"tu-vm-02">>}}]}] = procedure_store:list(<<"tu-vm-02">>),
    %% offered once
    ?assertEqual([], eagent_templates:offer(Proc)).
