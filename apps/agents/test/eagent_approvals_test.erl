%%% eagent_approvals_test.erl — what waits for an instance's owner
%%%
%%% A fake device API on loopback records every request it receives, so
%%% the tests see exactly when a write reaches the target.
-module(eagent_approvals_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2]).   %% cowboy handler: the fake device

-define(L, eagent_approvals_test_device).
-define(SEEN, eagent_approvals_test_seen).

policy_test() ->
    ?assertMatch(#{owner := null, writes := false, procedures := false}, eagent_approvals:policy(#{})),
    Owned = #{<<"owner">> => #{<<"name">> => <<"Ivan">>}},
    ?assertMatch(#{writes := true, procedures := false, expire_ms := 86_400_000}, eagent_approvals:policy(Owned)),
    ?assertMatch(#{writes := false, procedures := true, expire_ms := 7_200_000},
                 eagent_approvals:policy(Owned#{<<"approval">> => #{<<"writes">> => false, <<"procedures">> => true,
                                                                    <<"expire_hours">> => 2}})),
    %% without an owner nothing waits, whatever approval says
    ?assertMatch(#{writes := false, procedures := false},
                 eagent_approvals:policy(#{<<"approval">> => #{<<"writes">> => true, <<"procedures">> => true}})).

approvals_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [fun write_waits_until_approved/0,
                fun rejected_write_never_runs/0,
                fun without_owner_writes_run/0,
                fun procedure_waits_for_owner/0,
                fun invalid_settings/0,
                fun a_domains_kind/0] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/approvals_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"},
                                                          {"AGENTS_PROCEDURES_DIR", "procedures"},
                                                          {"AGENTS_STATS_DIR", "stats"}]],
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    ets:new(?SEEN, [named_table, public, bag]),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', [{"/[...]", ?MODULE, []}]}])}}),
    Pids = [start(M) || M <- [agent_tools, procedure_store, device_profiles, eagent_approvals]],
    Base = list_to_binary("http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ "/api"),
    Pump = #{<<"name">> => <<"Pump A">>, <<"api_base_url">> => Base, <<"api_access">> => <<"read_write">>},
    {ok, _} = device_profiles:put_profile(Pump#{<<"id">> => <<"pump-a">>, <<"owner">> => #{<<"name">> => <<"Ivan">>}}),
    {ok, _} = device_profiles:put_profile(Pump#{<<"id">> => <<"pump-free">>}),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"pump-p">>, <<"name">> => <<"Pump P">>,
                                            <<"owner">> => #{<<"name">> => <<"Maria">>},
                                            <<"approval">> => #{<<"procedures">> => true}}),
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    cowboy:stop_listener(?L),
    ets:delete(?SEEN),
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_PROCEDURES_DIR", "AGENTS_STATS_DIR"]],
    file:del_dir_r(Dir).

write_waits_until_approved() ->
    Write = #{<<"device">> => <<"pump-a">>, <<"path">> => <<"/speed">>, <<"method">> => <<"post">>,
              <<"body">> => #{<<"rpm">> => 1200}},
    {ok, Told} = device_api_tool:call(Write),
    #{<<"status">> := <<"waiting_for_owner">>, <<"approval_id">> := Id, <<"owner">> := <<"Ivan">>} = jsx:decode(Told, [return_maps]),
    ?assertEqual([], seen(<<"POST">>)),                       %% nothing reached the device
    %% the model retrying does not queue it twice
    {ok, Again} = device_api_tool:call(Write),
    ?assertMatch(#{<<"approval_id">> := Id}, jsx:decode(Again, [return_maps])),
    ?assertMatch([#{id := Id, kind := <<"write">>, summary := <<"POST /speed">>}],
                 eagent_approvals:list(#{instance => <<"pump-a">>})),
    %% reads are not held
    {ok, _} = device_api_tool:call(#{<<"device">> => <<"pump-a">>, <<"path">> => <<"/status">>}),
    ?assertEqual([<<"/api/status">>], seen(<<"GET">>)),
    {ok, A} = eagent_approvals:decide(Id, approve, <<"Ivan">>, <<"ok, slow down">>),
    ?assertMatch(#{status := <<"executed">>, decided_by := <<"Ivan">>, note := <<"ok, slow down">>}, A),
    ?assertNotEqual(nomatch, binary:match(maps:get(result, A), <<"\"status\":200">>)),
    ?assertEqual([<<"/api/speed">>], seen(<<"POST">>)),
    ?assertEqual({error, {not_pending, <<"executed">>}}, eagent_approvals:decide(Id, approve, null, null)),
    ?assertEqual([], eagent_approvals:list(#{instance => <<"pump-a">>})).

rejected_write_never_runs() ->
    {ok, Told} = device_api_tool:call(#{<<"device">> => <<"pump-a">>, <<"path">> => <<"/stop">>,
                                        <<"method">> => <<"DELETE">>}),
    #{<<"approval_id">> := Id} = jsx:decode(Told, [return_maps]),
    {ok, #{status := <<"rejected">>}} = eagent_approvals:decide(Id, reject, <<"Ivan">>, null),
    ?assertEqual([], seen(<<"DELETE">>)),
    ?assertEqual({error, not_found}, eagent_approvals:decide(<<"appr_none">>, approve, null, null)).

without_owner_writes_run() ->
    {ok, Body} = device_api_tool:call(#{<<"device">> => <<"pump-free">>, <<"path">> => <<"/speed">>,
                                        <<"method">> => <<"PUT">>, <<"body">> => #{<<"rpm">> => 900}}),
    ?assertMatch(#{<<"status">> := 200}, jsx:decode(Body, [return_maps])),
    ?assertEqual([<<"/api/speed">>], seen(<<"PUT">>)).

procedure_waits_for_owner() ->
    Mk = fun(Id) ->
             Now = erlang:system_time(millisecond),
             ok = procedure_store:put_procedure(#{<<"id">> => Id, <<"instance">> => <<"pump-p">>,
                 <<"example">> => <<"pressure now?">>, <<"norm">> => Id, <<"kind">> => <<"answer">>,
                 <<"steps">> => [], <<"answer">> => <<"4 bar">>, <<"status">> => <<"progenitor">>,
                 <<"source_traces">> => [], <<"fast_traces">> => [], <<"uses">> => 0, <<"model_runs">> => 1,
                 <<"created_at">> => Now, <<"updated_at">> => Now})
         end,
    Mk(<<"proc_a">>), Mk(<<"proc_b">>),
    {ok, #{<<"status">> := <<"awaiting_approval">>}} = fast_path:trust(<<"proc_a">>, <<"confirmed">>),
    {ok, #{<<"status">> := <<"awaiting_approval">>}} = fast_path:trust(<<"proc_b">>, <<"confirmed">>),
    %% while waiting it never runs
    {ok, PA} = procedure_store:get(<<"proc_a">>),
    ?assertMatch({none, {procedure_not_trusted, <<"awaiting_approval">>}},
                 fast_path:select([{1.0, PA}], #{<<"id">> => <<"pump-p">>}, <<"pressure now?">>)),
    Pending = eagent_approvals:list(#{instance => <<"pump-p">>}),
    ?assertEqual(2, length(Pending)),
    [A] = [X || #{procedure := <<"proc_a">>} = X <- Pending],     %% by procedure: same-ms requests have no order
    [B] = [X || #{procedure := <<"proc_b">>} = X <- Pending],
    ?assertMatch(#{kind := <<"procedure">>, procedure := <<"proc_a">>, owner := #{<<"name">> := <<"Maria">>}}, A),
    {ok, #{status := <<"approved">>}} = eagent_approvals:decide(maps:get(id, A), approve, <<"Maria">>, null),
    {ok, #{status := <<"rejected">>}} = eagent_approvals:decide(maps:get(id, B), reject, <<"Maria">>, null),
    ?assertMatch({ok, #{<<"status">> := <<"committed">>, <<"committed_at">> := _}}, procedure_store:get(<<"proc_a">>)),
    ?assertMatch({ok, #{<<"status">> := <<"retired">>}}, procedure_store:get(<<"proc_b">>)).

invalid_settings() ->
    Bad = fun(K, V) ->
              {error, {invalid, F, _}} = device_profiles:validate(#{<<"id">> => <<"x">>, <<"name">> => <<"X">>, K => V}),
              F
          end,
    ?assertEqual(<<"owner">>, Bad(<<"owner">>, #{<<"contact">> => <<"x@y">>})),
    ?assertEqual(<<"owner.contact">>, Bad(<<"owner">>, #{<<"name">> => <<"I">>, <<"contact">> => 5})),
    ?assertEqual(<<"approval.expire_hours">>, Bad(<<"approval">>, #{<<"expire_hours">> => 0})),
    ?assertEqual(<<"approval.writes">>, Bad(<<"approval">>, #{<<"writes">> => <<"yes">>})).

%% -- helpers -------------------------------------------------------------------

seen(Method) -> lists:sort([P || {M, P} <- ets:tab2list(?SEEN), M =:= Method]).

start(M) ->
    case whereis(M) of undefined -> ok; Old -> catch gen_server:stop(Old) end,
    {ok, Pid} = case M of
        agent_tools -> agent_tools:start_link(#{});
        _ -> M:start_link()
    end,
    unlink(Pid),
    Pid.

init(Req0, State) ->
    ets:insert(?SEEN, {cowboy_req:method(Req0), cowboy_req:path(Req0)}),
    {ok, cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, <<"{\"ok\":true}">>, Req0), State}.

%% A domain's approval kind (eagent_ext): it expires as a write does; its module gets the
%% whole approval when it exports approved/2; its {error, Text} is kept as the text.
a_domains_kind() ->
    %% from an empty registry: another extension registered earlier in the run
    %% (a product's, with a kind of the same name) must not answer for it
    application:set_env(agents, extensions, []),
    ok = eagent_ext:load(),
    ok = eagent_ext:register(eagent_ext_test_ext),
    try a_domains_kind1() after application:unset_env(agents, extensions), persistent_term:erase({eagent_ext, registry}) end.

a_domains_kind1() ->
    {ok, #{id := Id, expires_at := Exp}} =
        eagent_approvals:request(#{instance => <<"pump-a">>, kind => action, action => #{<<"block">> => <<"10.0.0.9">>}}),
    ?assert(is_integer(Exp)),
    {ok, #{status := <<"executed">>, result := #{by := <<"Ivan">>, action := #{<<"block">> := <<"10.0.0.9">>}}}} =
        eagent_approvals:decide(Id, approve, <<"Ivan">>, null),
    {ok, #{id := Id2}} = eagent_approvals:request(#{instance => <<"pump-a">>, kind => action,
                                                     action => #{<<"block">> => <<"127.0.0.1">>}}),
    {ok, #{status := <<"failed">>, result := <<"lockout: 127.0.0.1 is loopback">>}} =
        eagent_approvals:decide(Id2, approve, <<"Ivan">>, null).

