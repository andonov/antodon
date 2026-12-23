%%% device_profiles_handler_test.erl — /api/profiles over real HTTP
-module(device_profiles_handler_test).
-include_lib("eunit/include/eunit.hrl").

-define(L, device_profiles_handler_test_listener).

http_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [fun create_and_read/0, fun validation_errors/0, fun agent_and_restart_hint/0,
                {timeout, 30, fun chat_without_agentlearn/0}, fun feedback_without_agentlearn/0,
                fun learning_unavailable/0, fun stats_endpoint/0,
                fun prompt_and_delete/0] end}.

setup() ->
    %% Antodon's model policy, as config/sys.config sets it (models:endpoint/2)
    application:set_env(models, endpoint_policy, {antodon_model, endpoint}),
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/profiles_http_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    os:putenv("AGENTS_PROFILES_DIR", Dir),
    os:putenv("AGENTS_PROCEDURES_DIR", filename:join(Dir, "procedures")),
    os:putenv("AGENTS_STATS_DIR", filename:join(Dir, "stats")),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    {ok, _} = application:ensure_all_started(models),      %% agents need their API client
    %% fresh processes: another suite may have left some running
    [catch gen_server:stop(N) || N <- [agent_tools, agent_registry, agent_supervisor, device_metrics,
                                       device_profiles,
                                       procedure_store, eagent_stats], whereis(N) =/= undefined],
    Pids = [begin {ok, P} = F(), unlink(P), P end
            || F <- [fun() -> agent_tools:start_link(#{}) end, fun() -> agent_registry:start_link(#{}) end,
                     fun agent_supervisor:start_link/0, fun device_metrics:start_link/0,
                     fun device_profiles:start_link/0, fun procedure_store:start_link/0,
                     fun eagent_stats:start_link/0]],
    Routes = [{"/api/learning", learning_handler, []},
              {"/api/eagents/stats", eagent_stats_handler, []},
              {"/api/profiles", device_profiles_handler, []},
              {"/api/profiles/:id", device_profiles_handler, []},
              {"/api/profiles/:id/:action", device_profiles_handler, []}],
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', Routes}])}}),
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    application:unset_env(models, endpoint_policy),     %% set by setup: not for the tests after
    cowboy:stop_listener(?L),
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    application:stop(models),
    os:unsetenv("AGENTS_PROFILES_DIR"),
    os:unsetenv("AGENTS_PROCEDURES_DIR"),
    os:unsetenv("AGENTS_STATS_DIR"),
    file:del_dir_r(Dir).

create_and_read() ->
    {200, #{<<"profile">> := #{<<"docs_domain">> := <<"plc-7">>}}} =
        req(put, "/api/profiles/plc-7", #{name => <<"Line 7 PLC">>, kind => <<"software">>,
                                          metrics => [#{name => <<"cycle_ms">>, unit => <<"ms">>, max => 20}]}),
    {200, #{<<"profiles">> := [#{<<"id">> := <<"plc-7">>, <<"name">> := <<"Line 7 PLC">>}]}} =
        req(get, "/api/profiles"),
    {200, #{<<"profile">> := #{<<"kind">> := <<"software">>}, <<"agent">> := #{<<"running">> := false},
            <<"docs">> := #{<<"indexed">> := false}}} = req(get, "/api/profiles/plc-7").

validation_errors() ->
    {400, #{<<"field">> := <<"kind">>}} = req(put, "/api/profiles/plc-8", #{name => <<"x">>, kind => <<"robot">>}),
    {400, #{<<"error">> := <<"id in body does not match the URL">>}} =
        req(put, "/api/profiles/plc-8", #{id => <<"other">>, name => <<"x">>}),
    {400, #{<<"field">> := <<"tools">>, <<"reason">> := <<"unknown or disabled tool: shell">>}} =
        req(put, "/api/profiles/plc-8", #{name => <<"x">>, tools => [<<"shell">>]}),
    {404, _} = req(get, "/api/profiles/plc-8").

agent_and_restart_hint() ->
    {200, #{<<"agent_id">> := <<"profile-plc-7">>, <<"started">> := true,
            <<"chat">> := <<"/api/agents/profile-plc-7/chat">>}} = req(post, "/api/profiles/plc-7/agent"),
    {200, #{<<"started">> := false}} = req(post, "/api/profiles/plc-7/agent"),
    %% saving the profile stops its agent: the next request starts it again
    {200, #{<<"profile">> := #{<<"name">> := <<"Line 7 PLC (v2)">>}}} =
        req(put, "/api/profiles/plc-7", #{name => <<"Line 7 PLC (v2)">>}),
    {200, #{<<"started">> := true}} = req(post, "/api/profiles/plc-7/agent").

%% agentlearn is not on this code path: plain agent chat. No model is
%% reachable (local default port), so the endpoint must report a 502.
chat_without_agentlearn() ->
    ?assertNot(eagent_chat:learning()),      %% agentlearn's code is here, its app is not running
    {400, _} = req(post, "/api/profiles/plc-7/chat", #{text => <<"wrong field">>}),
    {404, _} = req(post, "/api/profiles/nope/chat", #{message => <<"hi">>}),
    %% no model configured, nothing learned: a prepared explanation, not an error
    {200, #{<<"path">> := <<"template">>, <<"reply">> := Reply,
            <<"template">> := #{<<"cause">> := <<"no_model">>, <<"key">> := <<"no_procedure">>}}} =
        req(post, "/api/profiles/plc-7/chat", #{message => <<"cycle time ok?">>}),
    ?assertNotEqual(nomatch, binary:match(Reply, <<"no model is configured">>)).

%% A failed chat names the reason, never the request options around it.
public_error_hides_secrets_test() ->
    Reason = {agent_failed,
              {{{badmap, <<"{http_status,400}">>}, [{openai_chat, do_create_chat_completion, 4, []}]},
               {gen_server, call,
                [openai_chat, {create_chat_completion, <<"m">>, [],
                               #{api_key => <<"fvl_0123456789abcdef">>, base_url => <<"http://pearl-erl:8500/v1">>}},
                 60000]}}},
    Text = device_profiles_handler:public_error(<<"p">>, Reason),
    ?assertEqual(nomatch, binary:match(Text, <<"fvl_">>)),
    ?assertEqual(nomatch, binary:match(Text, <<"pearl-erl">>)),
    ?assertNotEqual(nomatch, binary:match(Text, <<"agent_failed">>)),
    ?assertNotEqual(nomatch, binary:match(Text, <<"http_status,400">>)),
    ?assertEqual(nomatch, binary:match(device_profiles_handler:public_error(<<"p">>,
                     {model_call_failed, #{<<"authorization">> => <<"Bearer abc">>}}), <<"Bearer">>)).

%% No agentlearn, no runs: the verdict is on the procedure.
feedback_without_agentlearn() ->
    Now = erlang:system_time(millisecond),
    ok = procedure_store:put_procedure(#{<<"id">> => <<"proc_fb">>, <<"instance">> => <<"plc-7">>,
        <<"example">> => <<"cycle time?">>, <<"norm">> => <<"cycle time">>, <<"kind">> => <<"answer">>,
        <<"steps">> => [], <<"answer">> => <<"20 ms">>, <<"status">> => <<"progenitor">>,
        <<"source_traces">> => [], <<"fast_traces">> => [], <<"uses">> => 0,
        <<"created_at">> => Now, <<"updated_at">> => Now}),
    {200, #{<<"status">> := <<"committed">>}} =
        req(post, "/api/profiles/plc-7/feedback", #{procedure => <<"proc_fb">>, helpful => true}),
    {200, #{<<"status">> := <<"retired">>}} =
        req(post, "/api/profiles/plc-7/feedback", #{procedure => <<"proc_fb">>, helpful => false}),
    {404, _} = req(post, "/api/profiles/other/feedback", #{procedure => <<"proc_fb">>, helpful => true}),
    {400, _} = req(post, "/api/profiles/plc-7/feedback", #{helpful => true}),
    {400, _} = req(post, "/api/profiles/plc-7/feedback", #{procedure => <<"proc_fb">>, helpful => <<"yes">>}).

%% The dashboard's figures; the failed chat above is in them.
stats_endpoint() ->
    {200, #{<<"totals">> := #{<<"runs">> := Runs, <<"template">> := Template}, <<"series">> := [_ | _],
            <<"instances">> := _, <<"learning">> := _}} = req(get, "/api/eagents/stats?window=1h"),
    ?assert(Runs >= 1 andalso Template >= 1),
    {200, #{<<"instance">> := <<"plc-7">>}} = req(get, "/api/eagents/stats?window=7d&instance=plc-7"),
    {400, _} = req(get, "/api/eagents/stats?window=2y").

learning_unavailable() ->
    {503, #{<<"error">> := <<"learn is not running in this node">>}} = req(get, "/api/learning").

prompt_and_delete() ->
    {200, #{<<"system_prompt">> := Prompt}} = req(get, "/api/profiles/plc-7/prompt"),
    ?assertNotEqual(nomatch, binary:match(Prompt, <<"Line 7 PLC (v2)">>)),
    ?assertNotEqual([], procedure_store:list(<<"plc-7">>)),
    {200, #{<<"status">> := <<"deleted">>, <<"procedures_deleted">> := 1}} = req(delete, "/api/profiles/plc-7"),
    ?assertEqual([], procedure_store:list(<<"plc-7">>)),
    {404, _} = req(get, "/api/profiles/plc-7"),
    {404, _} = req(post, "/api/profiles/plc-7/agent").

req(Method, Path) -> req(Method, Path, undefined).
req(Method, Path, Body) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ Path,
    R = case Body of
        undefined when Method =:= post -> {Url, [], "application/json", <<>>};
        undefined -> {Url, []};
        _ -> {Url, [], "application/json", jsx:encode(Body)}
    end,
    {ok, {{_, Status, _}, _, Resp}} = httpc:request(Method, R, [], [{body_format, binary}]),
    {Status, jsx:decode(Resp, [return_maps])}.
