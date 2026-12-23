%%% device_api_tool_test.erl — the device_api tool against a fake device
-module(device_api_tool_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2]).   %% cowboy handler: the fake device

-define(L, device_api_tool_test_device).
-define(LOG, device_api_tool_test_log).

api_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [fun get_with_query/0, fun read_only_refuses_writes/0, fun read_write_allows_post/0,
                fun bad_paths/0, fun bad_targets/0, fun big_response_truncated/0,
                fun redirect_not_followed/0, fun device_status_codes_passed_on/0] end}.

setup() ->
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    ets:new(?LOG, [named_table, public, bag]),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', [{"/api/[...]", ?MODULE, []}]}])}}),
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/devapi_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    os:putenv("AGENTS_PROFILES_DIR", Dir),
    Pids = [begin {ok, P} = F(), unlink(P), P end
            || F <- [fun() -> agent_tools:start_link(#{}) end, fun device_profiles:start_link/0]],
    Base = list_to_binary("http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ "/api"),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"ro">>, <<"name">> => <<"RO">>, <<"api_base_url">> => Base}),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"rw">>, <<"name">> => <<"RW">>, <<"api_base_url">> => Base,
                                            <<"api_access">> => <<"read_write">>}),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"noapi">>, <<"name">> => <<"No API">>}),
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    cowboy:stop_listener(?L),
    ets:delete(?LOG),
    os:unsetenv("AGENTS_PROFILES_DIR"),
    file:del_dir_r(Dir).

get_with_query() ->
    #{<<"status">> := 200, <<"body">> := Body, <<"truncated">> := false} =
        ok(#{<<"device">> => <<"ro">>, <<"path">> => <<"/status">>, <<"query">> => #{<<"verbose">> => 1}}),
    ?assertEqual(<<"GET /api/status verbose=1">>, Body).

read_only_refuses_writes() ->
    ?assertMatch({error, {read_only_device_api, <<"POST">>, _}},
                 device_api_tool:call(#{<<"device">> => <<"ro">>, <<"path">> => <<"/setpoint">>,
                                        <<"method">> => <<"post">>, <<"body">> => #{<<"bar">> => 5}})),
    ?assertEqual([], [x || {req, <<"POST">>, _} <- ets:tab2list(?LOG)]).

read_write_allows_post() ->
    #{<<"status">> := 200, <<"body">> := Body} =
        ok(#{<<"device">> => <<"rw">>, <<"path">> => <<"/setpoint">>, <<"method">> => <<"POST">>,
             <<"body">> => #{<<"bar">> => 5}}),
    ?assertEqual(<<"POST /api/setpoint {\"bar\":5}">>, Body).

bad_paths() ->
    [?assertMatch({error, {invalid_path, _, _}},
                  device_api_tool:call(#{<<"device">> => <<"ro">>, <<"path">> => P}))
     || P <- [<<"http://10.0.0.9/x">>, <<"/../admin">>, <<"status">>, <<"">>, <<"/a#b">>]],
    ?assertMatch({error, {missing_argument, <<"path">>}}, device_api_tool:call(#{<<"device">> => <<"ro">>})),
    ?assertMatch({error, {read_only_device_api, <<"TRACE">>, _}},
                 device_api_tool:call(#{<<"device">> => <<"ro">>, <<"path">> => <<"/x">>, <<"method">> => <<"TRACE">>})),
    ?assertMatch({error, {method_not_supported, <<"TRACE">>}},
                 device_api_tool:call(#{<<"device">> => <<"rw">>, <<"path">> => <<"/x">>, <<"method">> => <<"TRACE">>})).

bad_targets() ->
    ?assertMatch({error, {unknown_device, <<"nope">>}},
                 device_api_tool:call(#{<<"device">> => <<"nope">>, <<"path">> => <<"/x">>})),
    ?assertMatch({error, {no_device_api, <<"noapi">>, _}},
                 device_api_tool:call(#{<<"device">> => <<"noapi">>, <<"path">> => <<"/x">>})),
    ?assertMatch({error, {missing_argument, <<"device">>}}, device_api_tool:call(#{<<"path">> => <<"/x">>})).

big_response_truncated() ->
    #{<<"truncated">> := true, <<"body">> := B} = ok(#{<<"device">> => <<"ro">>, <<"path">> => <<"/big">>}),
    ?assertEqual(256 * 1024, byte_size(B)).

redirect_not_followed() ->
    ?assertMatch(#{<<"status">> := 302}, ok(#{<<"device">> => <<"ro">>, <<"path">> => <<"/redirect">>})).

device_status_codes_passed_on() ->
    ?assertMatch(#{<<"status">> := 404}, ok(#{<<"device">> => <<"ro">>, <<"path">> => <<"/missing">>})).

%% Also through agent_tools, as an agent would call it
ok(Args) ->
    {ok, Json} = agent_tools:execute_tool(device_api, Args),
    jsx:decode(Json, [return_maps]).

%% fake device
init(Req0, State) ->
    Method = cowboy_req:method(Req0),
    Path = cowboy_req:path(Req0),
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    ets:insert(?LOG, {req, Method, Path}),
    Req = case Path of
        <<"/api/big">> -> cowboy_req:reply(200, #{}, binary:copy(<<"x">>, 300 * 1024), Req1);
        <<"/api/redirect">> -> cowboy_req:reply(302, #{<<"location">> => <<"https://example.com/">>}, <<>>, Req1);
        <<"/api/missing">> -> cowboy_req:reply(404, #{}, <<"no">>, Req1);
        _ ->
            Qs = cowboy_req:qs(Req1),
            Echo = iolist_to_binary([Method, " ", Path, [[" ", Qs] || Qs =/= <<>>], [[" ", Body] || Body =/= <<>>]]),
            cowboy_req:reply(200, #{<<"content-type">> => <<"text/plain">>}, Echo, Req1)
    end,
    {ok, Req, State}.
