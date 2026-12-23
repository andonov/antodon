%%% outbound_policy_test.erl — local-only mode
-module(outbound_policy_test).
-include_lib("eunit/include/eunit.hrl").
-export([init/2]).  %% cowboy handler for the local test server

-define(L, outbound_policy_test_listener).

%% -- the switch -------------------------------------------------------------

switch_test_() ->
    {foreach, fun clear/0, fun(_) -> clear() end, [
        fun() -> ?assert(outbound_policy:local_only()) end,
        fun() -> os:putenv("AGENTS_LOCAL_ONLY", "false"),
                 ?assertNot(outbound_policy:local_only()) end,
        fun() -> application:set_env(models, local_only, false),
                 ?assertNot(outbound_policy:local_only()) end,
        fun() -> application:set_env(models, local_only, false),
                 os:putenv("AGENTS_LOCAL_ONLY", "true"),
                 ?assert(outbound_policy:local_only()) end
    ]}.

%% -- address classification ------------------------------------------------

check_url_test_() ->
    {foreach, fun clear/0, fun(_) -> clear() end, [
        fun local_and_private_allowed/0,
        fun public_refused/0,
        fun bad_urls/0,
        fun everything_allowed_when_off/0
    ]}.

local_and_private_allowed() ->
    [?assertEqual(ok, outbound_policy:check_url(U))
     || U <- ["http://127.0.0.1:8000/v1", <<"http://localhost/v1">>, "https://10.0.0.6:8094/v1",
              "http://172.17.0.1:8000", "http://192.168.0.7", "ws://[::1]:9000/mcp",
              "http://[fd12:3456::1]/v1"]].

public_refused() ->
    ?assertEqual({error, {non_local_endpoint, <<"8.8.8.8">>}}, outbound_policy:check_url("https://8.8.8.8/x")),
    ?assertEqual({error, {non_local_endpoint, <<"172.32.0.1">>}}, outbound_policy:check_url("http://172.32.0.1/")),
    ?assertEqual({error, {non_local_endpoint, <<"openrouter.ai">>}},
                 outbound_policy:check_url(<<"https://openrouter.ai/api/v1">>)),
    ?assertEqual({error, {non_local_endpoint, <<"::ffff:8.8.8.8">>}},
                 outbound_policy:check_url("http://[::ffff:8.8.8.8]/")),
    ?assertMatch({error, {unresolvable_host, _}},
                 outbound_policy:check_url("http://no-such-host.invalid/")).

bad_urls() ->
    ?assertMatch({error, {invalid_url, _}}, outbound_policy:check_url("ftp://127.0.0.1/x")),
    ?assertMatch({error, {invalid_url, _}}, outbound_policy:check_url("not a url")).

everything_allowed_when_off() ->
    os:putenv("AGENTS_LOCAL_ONLY", "false"),
    ?assertEqual(ok, outbound_policy:check_url("https://api.anthropic.com/v1")),
    ?assertEqual(ok, outbound_policy:check_host(<<"api.anthropic.com">>)).

%% -- request/4 ---------------------------------------------------------------

request_test_() ->
    {setup,
     fun() ->
         clear(),
         {ok, _} = application:ensure_all_started(inets),
         {ok, _} = application:ensure_all_started(cowboy),
         Routes = [{"/ok", ?MODULE, ok}, {"/redirect", ?MODULE, redirect}],
         {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                      #{env => #{dispatch => cowboy_router:compile([{'_', Routes}])}})
     end,
     fun(_) -> cowboy:stop_listener(?L), clear() end,
     [fun local_request_goes_through/0,
      fun external_request_never_sent/0,
      fun redirect_not_followed/0]}.

local_request_goes_through() ->
    ?assertMatch({ok, {{_, 200, _}, _, <<"hello">>}},
                 outbound_policy:request(get, {url("/ok"), []}, [], [{body_format, binary}])).

%% 8.8.8.8:9 would hang for the connect timeout if anything were sent.
external_request_never_sent() ->
    T0 = erlang:monotonic_time(millisecond),
    ?assertEqual({error, {non_local_endpoint, <<"8.8.8.8">>}},
                 outbound_policy:request(post, {"http://8.8.8.8:9/v1/chat/completions", [],
                                                "application/json", <<"{\"secret\":1}">>},
                                         [{connect_timeout, 5000}], [])),
    ?assert(erlang:monotonic_time(millisecond) - T0 < 1000).

redirect_not_followed() ->
    {ok, {{_, 302, _}, Headers, _}} =
        outbound_policy:request(get, {url("/redirect"), []}, [{autoredirect, true}], [{body_format, binary}]),
    ?assertEqual("https://example.com/leak", proplists:get_value("location", Headers)).

%% cowboy handler for the local test server
init(Req, ok) ->
    {ok, cowboy_req:reply(200, #{}, <<"hello">>, Req), ok};
init(Req, redirect) ->
    {ok, cowboy_req:reply(302, #{<<"location">> => <<"https://example.com/leak">>}, <<>>, Req), redirect}.

url(Path) ->
    "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ Path.

clear() ->
    os:unsetenv("AGENTS_LOCAL_ONLY"),
    application:unset_env(models, local_only).
