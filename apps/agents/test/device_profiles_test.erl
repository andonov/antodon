%%% device_profiles_test.erl
-module(device_profiles_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2]).   %% cowboy handler: fake OpenAI-compatible chat server

-define(L, device_profiles_test_listener).
-define(LOG, device_profiles_test_log).

-define(PUMP, #{<<"id">> => <<"pump-x200">>, <<"name">> => <<"X200 dosing pump">>,
                <<"description">> => <<"Dosing pump on line 3.">>,
                <<"metrics">> => [#{<<"name">> => <<"pressure_bar">>, <<"unit">> => <<"bar">>,
                                    <<"min">> => 0, <<"max">> => 6}]}).

%% -- validation (needs agent_tools for tool names) ---------------------------

validate_test_() ->
    {setup, fun start_tools/0, fun stop_all/1, [
        fun defaults/0,
        fun api_url_adds_http_request/0,
        fun invalid_inputs/0,
        fun prompt_mentions_everything/0,
        fun instance_path_names_the_project/0,
        {"a fixed temperature for an exact answer", fun temperature/0}
    ]}.

defaults() ->
    {ok, P} = device_profiles:validate(#{<<"id">> => <<"Pump-X200.v2">>, <<"name">> => <<"N">>}),
    ?assertMatch(#{<<"kind">> := <<"device">>, <<"docs_domain">> := <<"pump-x200_v2">>, <<"metrics">> := [],
                   <<"tools">> := [<<"device_metrics">>, <<"knowledge_base_retrieval">>]}, P).

api_url_adds_http_request() ->
    {ok, P} = device_profiles:validate(maps:merge(?PUMP, #{<<"api_base_url">> => <<"http://10.0.0.5/api">>})),
    ?assert(lists:member(<<"device_api">>, maps:get(<<"tools">>, P))),
    ?assertNot(lists:member(<<"http_request">>, maps:get(<<"tools">>, P))),
    ?assertEqual(<<"read">>, maps:get(<<"api_access">>, P)),
    ?assertMatch({error, {invalid, <<"api_access">>, _}},
                 device_profiles:validate(maps:merge(?PUMP, #{<<"api_base_url">> => <<"http://10.0.0.5/api">>,
                                                 <<"api_access">> => <<"admin">>}))),
    Prompt = device_profiles:build_prompt(P),
    ?assertNotEqual(nomatch, binary:match(Prompt, <<"with device_api, device \"pump-x200\"">>)),
    ?assertNotEqual(nomatch, binary:match(Prompt, <<"Access is read-only (GET).">>)).

invalid_inputs() ->
    Bad = fun(Change) -> {error, {invalid, F, _}} = device_profiles:validate(maps:merge(?PUMP, Change)), F end,
    ?assertEqual(<<"id">>, Bad(#{<<"id">> => <<"bad id">>})),
    ?assertEqual(<<"name">>, Bad(#{<<"name">> => <<>>})),
    ?assertEqual(<<"explanations">>, Bad(#{<<"explanations">> => #{<<"Bad Key">> => <<"x">>}})),
    ?assertEqual(<<"explanations">>, Bad(#{<<"explanations">> => #{<<"abnormal">> => <<>>}})),
    ?assertEqual(<<"explanations">>, Bad(#{<<"explanations">> => [<<"abnormal">>]})),
    {ok, #{<<"explanations">> := #{<<"abnormal:pressure_bar">> := <<"Too high: {value}">>}}} =
        device_profiles:validate(maps:merge(?PUMP, #{<<"explanations">> =>
                                                         #{<<"abnormal:pressure_bar">> => <<"Too high: {value}">>}})),
    ?assertEqual(<<"kind">>, Bad(#{<<"kind">> => <<"robot">>})),
    ?assertEqual(<<"kind">>, Bad(#{<<"kind">> => <<"task">>})),
    ?assertEqual(<<"kind">>, Bad(#{<<"kind">> => <<"area">>})),
    [?assertMatch({ok, #{<<"kind">> := K}}, device_profiles:validate(maps:put(<<"kind">>, K, ?PUMP)))
     || K <- [<<"software">>, <<"component">>, <<"person">>]],
    ?assertEqual(<<"docs_domain">>, Bad(#{<<"docs_domain">> => <<"Bad Domain">>})),
    ?assertEqual(<<"metrics.min">>, Bad(#{<<"metrics">> => [#{<<"name">> => <<"p">>, <<"min">> => 5, <<"max">> => 1}]})),
    ?assertEqual(<<"metrics.unit">>, Bad(#{<<"metrics">> => [#{<<"name">> => <<"p">>, <<"unit">> => 3}]})),
    ?assertEqual(<<"api_base_url">>, Bad(#{<<"api_base_url">> => <<"https://8.8.8.8/api">>})),
    ?assertEqual(<<"tools">>, Bad(#{<<"tools">> => [<<"no_such_tool">>]})),
    ?assertEqual(<<"tools">>, Bad(#{<<"tools">> => [<<"shell">>]})),          %% opt-in, not enabled
    ?assertEqual(<<"tools">>, Bad(#{<<"tools">> => [<<"web_search">>]})).     %% external, local-only

instance_path_names_the_project() ->
    os:unsetenv("EAGENT_INSTANCES_ROOT"),
    {ok, P} = device_profiles:validate(?PUMP),
    ?assertEqual(nomatch, binary:match(device_profiles:build_prompt(P), <<"Working directory">>)),
    os:putenv("EAGENT_INSTANCES_ROOT", "/srv/eagent/instances/"),
    try
        ?assertMatch(<<"Working directory: /srv/eagent/instances/pump-x200\n", _/binary>>,
                     device_profiles:build_prompt(P)),
        ?assertEqual(undefined, device_profiles:instance_path(<<"line3:pump">>)),
        ?assertMatch({error, {invalid, <<"id">>, _}},
                     device_profiles:put_profile(maps:put(<<"id">>, <<"line3:pump">>, ?PUMP)))
    after
        os:unsetenv("EAGENT_INSTANCES_ROOT")
    end.

prompt_mentions_everything() ->
    {ok, P} = device_profiles:validate(maps:merge(?PUMP, #{<<"instructions">> => <<"Never run dry.">>})),
    Prompt = device_profiles:build_prompt(P),
    [?assertNotEqual(nomatch, binary:match(Prompt, Needle))
     || Needle <- [<<"\"X200 dosing pump\" (id: pump-x200)">>, <<"domain \"pump-x200\"">>,
                   <<"device \"pump-x200\"">>, <<"pressure_bar (bar), normal range 0 to 6">>,
                   <<"Never run dry.">>]],
    ?assertEqual(nomatch, binary:match(Prompt, <<"http_request">>)).

%% -- store, persistence, agents ------------------------------------------------

store_test_() ->
    {setup, fun setup_store/0, fun cleanup_store/1,
     fun(_) -> [
        {"put, get, list",                       fun put_get_list/0},
        {"persisted and reloaded",               fun reload_from_disk/0},
        {"stored disabled tool is dropped",      fun lenient_load/0},
        {"start agent, reuse, restart",          fun agent_lifecycle/0},
        {"agent chat carries profile + tools",   {timeout, 30, fun agent_chat/0}},
        {"calculate: false drops the tool",      {timeout, 30, fun no_calculate/0}},
        {"overview shows readiness",             fun overview/0},
        {"dead agent is forgotten",              fun agent_death/0},
        {"related owners follow changes",       fun related_follow_changes/0},
        {"delete stops agent, removes file",     fun delete/0}
     ] end}.

setup_store() ->
    %% Antodon's model policy, as config/sys.config sets it (models:endpoint/2)
    application:set_env(models, endpoint_policy, {antodon_model, endpoint}),
    %% Antodon's tools, approval kind and profile sections (antodon_ext, eAgent 0.6.0)
    ok = eagent_ext:register(antodon_ext),
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/profiles_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    os:putenv("AGENTS_PROFILES_DIR", Dir),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    ets:new(?LOG, [named_table, public, bag]),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile(
                                     [{'_', [{"/v1/chat/completions", ?MODULE, []}]}])}}),
    os:putenv("VLLM_BASE_URL", "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ "/v1"),
    os:putenv("LLM_MODEL", "fvllmp-chat"),
    {ok, _} = application:ensure_all_started(models),
    Pids = [start(M) || M <- [agent_tools, agent_registry, agent_supervisor, device_metrics,
                              device_profiles]],
    #{dir => Dir, pids => Pids}.

cleanup_store(#{dir := Dir, pids := Pids}) ->
    application:unset_env(models, endpoint_policy),     %% set by setup: not for the tests after
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    application:stop(models),
    cowboy:stop_listener(?L),
    catch ets:delete(?LOG),
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "VLLM_BASE_URL", "LLM_MODEL"]],
    file:del_dir_r(Dir).

put_get_list() ->
    {ok, P} = device_profiles:put_profile(?PUMP),
    ?assertEqual({ok, P}, device_profiles:get_profile(<<"pump-x200">>)),
    ?assertMatch([#{<<"id">> := <<"pump-x200">>, <<"agent_id">> := null}], device_profiles:list_profiles()),
    ?assertEqual({error, not_found}, device_profiles:get_profile(<<"nope">>)).

reload_from_disk() ->
    ?assert(filelib:is_regular(filename:join(os:getenv("AGENTS_PROFILES_DIR"), "pump-x200.json"))),
    restart(device_profiles),
    ?assertMatch({ok, #{<<"name">> := <<"X200 dosing pump">>}}, device_profiles:get_profile(<<"pump-x200">>)).

lenient_load() ->
    File = filename:join(os:getenv("AGENTS_PROFILES_DIR"), "plc-1.json"),
    ok = file:write_file(File, jsx:encode(#{<<"id">> => <<"plc-1">>, <<"name">> => <<"PLC">>,
                                            <<"tools">> => [<<"device_metrics">>, <<"shell">>]})),
    restart(device_profiles),
    ?assertMatch({ok, #{<<"tools">> := [<<"device_metrics">>]}}, device_profiles:get_profile(<<"plc-1">>)),
    ok = device_profiles:delete_profile(<<"plc-1">>).

agent_lifecycle() ->
    {ok, #{agent_id := <<"profile-pump-x200">>, pid := Pid1, started := true}} =
        device_profiles:start_agent(<<"pump-x200">>),
    ?assertMatch({ok, Pid1}, agent_registry:find_agent(<<"profile-pump-x200">>)),
    ?assertMatch({ok, #{pid := Pid1, started := false}}, device_profiles:start_agent(<<"pump-x200">>)),
    {ok, #{pid := Pid2, started := true}} = device_profiles:start_agent(<<"pump-x200">>, #{restart => true}),
    ?assertNotEqual(Pid1, Pid2),
    ?assertNot(is_process_alive(Pid1)),
    ?assertMatch({ok, Pid2}, agent_registry:find_agent(<<"profile-pump-x200">>)).

agent_chat() ->
    {ok, <<"profile-pump-x200">>, Pid} = device_profiles:agent_of(<<"pump-x200">>),
    Reply = agent:chat(Pid, <<"Is the pressure ok?">>),
    ?assertNotEqual(nomatch, string:find(Reply, "pump reply")),
    [Req] = [R || {req, R} <- ets:tab2list(?LOG)],
    ?assertEqual(<<"fvllmp-chat">>, maps:get(<<"model">>, Req)),
    [#{<<"role">> := <<"system">>, <<"content">> := Sys} | _] = maps:get(<<"messages">>, Req),
    ?assertNotEqual(nomatch, binary:match(Sys, <<"device \"pump-x200\"">>)),
    ToolNames = lists:sort([N || #{<<"function">> := #{<<"name">> := N}} <- maps:get(<<"tools">>, Req, [])]),
    ?assertEqual([<<"calculate">>, <<"device_metrics">>, <<"knowledge_base_retrieval">>], ToolNames).

no_calculate() ->
    Pump = ?PUMP,
    {ok, _} = device_profiles:put_profile(Pump#{<<"id">> => <<"pump-nocalc">>, <<"calculate">> => false}),
    {ok, #{pid := Pid}} = device_profiles:start_agent(<<"pump-nocalc">>),
    ets:delete_all_objects(?LOG),
    _ = agent:chat(Pid, <<"Is the pressure ok?">>),
    [Req] = [R || {req, R} <- ets:tab2list(?LOG)],
    ToolNames = lists:sort([N || #{<<"function">> := #{<<"name">> := N}} <- maps:get(<<"tools">>, Req, [])]),
    ?assertEqual([<<"device_metrics">>, <<"knowledge_base_retrieval">>], ToolNames),
    ?assertMatch({error, {invalid, <<"calculate">>, _}},
                 device_profiles:put_profile(Pump#{<<"id">> => <<"pump-x">>, <<"calculate">> => <<"no">>})),
    ok = device_profiles:delete_profile(<<"pump-nocalc">>).

overview() ->
    {ok, _} = device_metrics:record(<<"pump-x200">>, #{<<"pressure_bar">> => 5.0, <<"rpm">> => 900}, undefined),
    {ok, O} = device_profiles:overview(<<"pump-x200">>),
    ?assertMatch(#{<<"agent">> := #{<<"running">> := true, <<"agent_id">> := <<"profile-pump-x200">>},
                   <<"docs">> := #{<<"domain">> := <<"pump-x200">>, <<"indexed">> := false},
                   <<"metrics">> := #{<<"declared">> := [<<"pressure_bar">>],
                                      <<"declared_not_reporting">> := [],
                                      <<"reporting_not_declared">> := [<<"rpm">>]}}, O).

agent_death() ->
    {ok, _, Pid} = device_profiles:agent_of(<<"pump-x200">>),
    exit(Pid, kill),
    wait(fun() -> device_profiles:agent_of(<<"pump-x200">>) =:= none end, 50),
    ?assertEqual(none, device_profiles:agent_of(<<"pump-x200">>)),
    ?assertMatch({error, _}, agent_registry:find_agent(<<"profile-pump-x200">>)).

%% dependents come from an index kept by device_profiles: it must follow
%% every change and delete, as the full scan it replaces did
related_follow_changes() ->
    Valve = maps:merge(?PUMP, #{<<"id">> => <<"valve-1">>, <<"name">> => <<"Valve 1">>}),
    {ok, _} = device_profiles:put_profile(Valve),
    Names = fun() -> binary:match(device_profiles:prompt(<<"valve-1">>), <<"pump-x200">>) =/= nomatch end,
    ?assertNot(Names()),
    {ok, _} = device_profiles:put_profile(maps:merge(?PUMP, #{<<"depends_on">> => [<<"valve-1">>]})),
    ?assert(Names()),
    ?assertNotEqual(nomatch, binary:match(device_profiles:prompt(<<"valve-1">>), <<"They depend on this one">>)),
    ?assertNotEqual(nomatch, binary:match(device_profiles:prompt(<<"pump-x200">>), <<"valve-1">>)),
    {ok, _} = device_profiles:put_profile(?PUMP),
    ?assertNot(Names()),
    {ok, _} = device_profiles:put_profile(maps:merge(?PUMP, #{<<"depends_on">> => [<<"valve-1">>]})),
    ?assert(Names()),
    ok = device_profiles:delete_profile(<<"valve-1">>),
    ?assertEqual({error, not_found}, device_profiles:prompt(<<"valve-1">>)),
    %% the pump's own prompt no longer names a valve that is gone
    ?assertEqual(nomatch, binary:match(device_profiles:prompt(<<"pump-x200">>), <<"Valve 1">>)),
    {ok, _} = device_profiles:put_profile(?PUMP).

delete() ->
    {ok, #{pid := Pid}} = device_profiles:start_agent(<<"pump-x200">>),
    ok = device_profiles:delete_profile(<<"pump-x200">>),
    ?assertNot(is_process_alive(Pid)),
    ?assertNot(filelib:is_regular(filename:join(os:getenv("AGENTS_PROFILES_DIR"), "pump-x200.json"))),
    ?assertEqual({error, not_found}, device_profiles:delete_profile(<<"pump-x200">>)).

%% fake chat server
init(Req0, State) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    ets:insert(?LOG, {req, jsx:decode(Body, [return_maps])}),
    Resp = #{<<"choices">> => [#{<<"index">> => 0, <<"finish_reason">> => <<"stop">>,
                                 <<"message">> => #{<<"role">> => <<"assistant">>,
                                                    <<"content">> => <<"pump reply">>}}]},
    {ok, cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>},
                          jsx:encode(Resp), Req1), State}.

%% -- helpers ------------------------------------------------------------------

start_tools() ->
    %% Antodon's profile sections (antodon_ext, eAgent 0.6.0)
    ok = eagent_ext:register(antodon_ext),
    [start(agent_tools)].

stop_all(Pids) -> [catch gen_server:stop(P) || P <- Pids].

%% A fresh process, replacing one another suite left running.
start(M) ->
    case whereis(M) of
        undefined -> ok;
        Old -> catch gen_server:stop(Old)
    end,
    {ok, Pid} = case M of
        agent_tools -> agent_tools:start_link(#{});
        agent_registry -> agent_registry:start_link(#{});
        _ -> M:start_link()
    end,
    unlink(Pid),
    Pid.

restart(M) ->
    gen_server:stop(M),
    start(M).

wait(_, 0) -> ok;
wait(F, N) -> case F() of true -> ok; false -> receive after 20 -> wait(F, N - 1) end end.

%% Attaching owners that share a dependency (the Antodon team, 19 December 2026): each target's
%% dependents are a set, so 20,000 owners under one site index in well under a second (a
%% sorted list re-sorted on every put took minutes); relations/2 and unindex/2 still right.
shared_dependency_index_test() ->
    S0 = #{dependents => #{}, profiles => #{}},
    Ids = [<<"own-", (integer_to_binary(I))/binary>> || I <- lists:seq(1, 20000)],
    {Us, S1} = timer:tc(fun() ->
                   lists:foldl(fun(Id, S) -> device_profiles:index(#{<<"id">> => Id, <<"depends_on">> => [<<"site">>]}, S) end,
                               S0, Ids)
               end),
    ?assert(Us < 1_000_000),
    #{dependents := #{<<"site">> := Set}} = S1,
    ?assertEqual(20000, map_size(Set)),
    Site = #{<<"id">> => <<"site">>},
    Rel = device_profiles:relations(Site, S1#{profiles => maps:from_list([{I, #{<<"id">> => I}} || I <- lists:sublist(Ids, 3)])}),
    ?assertEqual(lists:sort([<<"site">> | lists:sublist(Ids, 3)]), lists:sort(maps:keys(Rel))),
    S2 = lists:foldl(fun(Id, S) -> device_profiles:unindex(#{<<"id">> => Id, <<"depends_on">> => [<<"site">>]}, S) end,
                     S1, Ids),
    ?assertEqual(#{}, maps:get(dependents, S2)).

%% An answer that must be exact (a card, a schema, a term) is asked for at a fixed
%% temperature; without one the caller's creativity, and without that the model server's
%% own default decides (L2's team leader wrote its cards at the server's 0.7 and mistyped
%% terms, 20 December 2026).
temperature() ->
    {ok, P} = device_profiles:validate(maps:merge(?PUMP, #{<<"temperature">> => 0})),
    ?assertEqual(0, maps:get(<<"temperature">>, P)),
    {ok, _} = device_profiles:validate(maps:merge(?PUMP, #{<<"temperature">> => 1.5})),
    ?assertMatch({error, {invalid, <<"temperature">>, _}},
                 device_profiles:validate(maps:merge(?PUMP, #{<<"temperature">> => 2.5}))),
    ?assertMatch({error, {invalid, <<"temperature">>, _}},
                 device_profiles:validate(maps:merge(?PUMP, #{<<"temperature">> => <<"0">>}))),
    ?assertMatch({error, {invalid, <<"temperature">>, _}},
                 device_profiles:validate(maps:merge(?PUMP, #{<<"temperature">> => -0.1}))).
