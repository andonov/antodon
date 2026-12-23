%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_handler_test.erl — the security console's API through the real
%% listener (v1 paths, token check, routes) with the parts behind it
%% running: findings, verdicts, firewall, kill switch, events, audit.
-module(antodon_handler_test).
-include_lib("eunit/include/eunit.hrl").

-define(L, antodon_console_test).
-define(TOKEN, "console-test-token-0123456789abcdef").

console_test_() ->
    case respond_helper_test:start_helper_available() of
        false -> {"antodon-helper not built (make helper): skipped", []};
        true -> {setup, fun setup/0, fun cleanup/1, fun(_) -> [
                    {"the page and the home redirect", fun page/0},
                    {"token required; JSON required for changes", fun guards/0},
                    {"overview", fun overview/0},
                    {"a finding: list, detail, verdict", fun findings/0},
                    {"firewall: block, list, unblock, refusal", fun firewall/0},
                    {"kill switch", fun guard/0},
                    {"event search", fun events/0},
                    {"audit: list and verify", fun audit/0}
                ] end}
    end.

setup() ->
    %% Antodon's tools, approval kind and profile sections (antodon_ext, eAgent 0.6.0)
    ok = eagent_ext:register(antodon_ext),
    %% "/" opens the console: eAgent's home setting, as antodon-env.sh sets it
    os:putenv("EAGENT_HOME", "/antodon"),
    Ctx = respond_helper_test:start_helper("ah"),
    Dir = maps:get(dir, Ctx),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"},
                                                          {"AGENTS_PROCEDURES_DIR", "procedures"},
                                                          {"AGENTS_STATS_DIR", "stats"},
                                                          {"ANTODON_AUDIT_DIR", "audit"},
                                                          {"ANTODON_EVENTS_DIR", "events"}]],
    os:putenv("AGENTS_API_TOKEN", ?TOKEN),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    ok = evstore:init_counters(),
    Start = fun(M, F) ->
                case whereis(M) of undefined -> ok; Old -> catch gen_server:stop(Old) end,
                {ok, P} = F(), unlink(P), P
            end,
    Pids = [Start(audit_log, fun() -> audit_log:start_link(#{dir => filename:join(Dir, "audit")}) end),
            Start(agent_tools, fun() -> agent_tools:start_link(#{}) end),
            Start(procedure_store, fun procedure_store:start_link/0),
            Start(device_profiles, fun device_profiles:start_link/0),
            Start(eagent_approvals, fun eagent_approvals:start_link/0),
            Start(eagent_monitor, fun eagent_monitor:start_link/0),
            Start(evstore_index, fun() -> evstore_index:start_link(filename:join(Dir, "events")) end),
            Start(evstore_writer, fun() -> evstore_writer:start_link(filename:join(Dir, "events")) end),
            Start(respond_guard, fun() -> respond_guard:start_link(#{dir => Dir}) end),
            Start(respond_verify, fun() -> respond_verify:start_link(#{verify_after_ms => 3_600_000}) end)],
    ok = nova_auth:init_token(),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile(eagent_router:dispatch())},
                                   middlewares => [eagent_api_v1, nova_auth, cowboy_router, cowboy_handler]}),
    put(port, ranch:get_port(?L)),
    persistent_term:put({?MODULE, port}, ranch:get_port(?L)),
    Ctx#{pids => Pids}.

cleanup(#{pids := Pids} = Ctx) ->
    cowboy:stop_listener(?L),
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_PROCEDURES_DIR", "AGENTS_STATS_DIR", "ANTODON_AUDIT_DIR",
                             "ANTODON_EVENTS_DIR", "AGENTS_API_TOKEN"]],
    respond_helper_test:stop_helper(Ctx).

%% -- requests --------------------------------------------------------------------

url(Path) -> "http://127.0.0.1:" ++ integer_to_list(persistent_term:get({?MODULE, port})) ++ Path.

req(get, Path) -> req(get, Path, none, [{"authorization", "Bearer " ++ ?TOKEN}]);
req(post, Path) -> req(post, Path, #{}).
req(post, Path, Body) when is_map(Body) ->
    req(post, Path, {"application/json", jsx:encode(Body)}, [{"authorization", "Bearer " ++ ?TOKEN}]).
req(Method, Path, Body, Headers) ->
    R = case Body of
        none -> {url(Path), Headers};
        {Type, B} -> {url(Path), Headers, Type, B}
    end,
    {ok, {{_, Status, _}, RespHeaders, RespBody}} = httpc:request(Method, R, [{autoredirect, false}], [{body_format, binary}]),
    case proplists:get_value("content-type", RespHeaders) of
        "application/json" ++ _ -> {Status, jsx:decode(RespBody, [return_maps])};
        _ -> {Status, RespHeaders, RespBody}
    end.

%% -- tests -----------------------------------------------------------------------

page() ->
    {200, _, Html} = req(get, "/antodon", none, [{"authorization", "Bearer " ++ ?TOKEN}]),
    ?assertNotEqual(nomatch, binary:match(Html, <<"/antodon/antodon.js">>)),
    {200, _, Js} = req(get, "/antodon/antodon.js", none, [{"authorization", "Bearer " ++ ?TOKEN}]),
    ?assertEqual(nomatch, binary:match(Js, <<"innerHTML">>)),
    {302, H, _} = req(get, "/", none, [{"authorization", "Bearer " ++ ?TOKEN}]),
    "/antodon" = proplists:get_value("location", H).

guards() ->
    {401, _} = req(get, "/api/v1/overview", none, []),
    {401, _} = req(post, "/api/v1/guard/kill_switch_on", {"application/json", <<"{}">>}, []),
    %% a cross-site form cannot send JSON: other content types are refused
    {415, _} = req(post, "/api/v1/guard/kill_switch_on", {"application/x-www-form-urlencoded", <<"a=1">>},
                   [{"authorization", "Bearer " ++ ?TOKEN}]),
    {415, _} = req(post, "/api/v1/guard/kill_switch_on", {"text/plain", <<"{}">>}, [{"authorization", "Bearer " ++ ?TOKEN}]),
    #{kill_switch := false} = respond_guard:status(),
    {400, _} = req(post, "/api/v1/firewall/block", {"application/json", <<"not json">>}, [{"authorization", "Bearer " ++ ?TOKEN}]),
    {404, _} = req(post, "/api/v1/guard/explode").

overview() ->
    {200, O} = req(get, "/api/v1/overview"),
    #{<<"findings">> := #{<<"open">> := _, <<"by_severity">> := #{<<"5">> := _}}, <<"approvals">> := #{<<"pending">> := 0},
      <<"firewall">> := #{<<"helper">> := <<"ok">>, <<"blocks">> := _}, <<"guard">> := #{<<"kill_switch">> := false},
      <<"model">> := #{<<"configured">> := _}, <<"audit">> := #{<<"records">> := _, <<"head">> := Head},
      <<"source_url">> := _, <<"host">> := _} = O,
    ?assertEqual(64, byte_size(Head)).

findings() ->
    Rule = #{id => <<"antodon-r0-ssh-brute-force">>, title => <<"SSH brute force">>, level => <<"high">>,
             tags => [<<"attack.credential_access">>, <<"attack.t1110.001">>]},
    Ev = #{<<"class_uid">> => 3002, <<"status_id">> => 2, <<"time">> => erlang:system_time(millisecond),
           <<"message">> => <<"Failed password for root from 203.0.113.50">>,
           <<"src_endpoint">> => #{<<"ip">> => <<"203.0.113.50">>},
           <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => <<"ssh">>}}},
    ok = detect_findings:on_hit(Rule, #{kind => correlation, group => #{<<"src_endpoint.ip">> => <<"203.0.113.50">>},
                                        count => 20, events => [Ev]}),
    {200, #{<<"findings">> := [#{<<"id">> := Id, <<"severity_id">> := 4, <<"instance">> := <<"ssh">>}]}} =
        req(get, "/api/v1/findings"),
    {200, #{<<"findings">> := []}} = req(get, "/api/v1/findings?min_severity=5"),
    {200, #{<<"finding">> := #{<<"evidence">> := [#{<<"src_ip">> := <<"203.0.113.50">>}],
                               <<"attack">> := #{<<"techniques">> := [<<"T1110.001">>]}}}} =
        req(get, "/api/v1/findings/" ++ binary_to_list(Id)),
    {404, _} = req(get, "/api/v1/findings/alert_nope"),
    {200, #{<<"finding">> := #{<<"status">> := <<"resolved">>, <<"verdict">> := <<"false_positive">>,
                               <<"verdict_note">> := <<"our scanner">>}}} =
        req(post, "/api/v1/findings/" ++ binary_to_list(Id) ++ "/false_positive", #{note => <<"our scanner">>}),
    {200, #{<<"findings">> := []}} = req(get, "/api/v1/findings"),
    {200, #{<<"findings">> := [_]}} = req(get, "/api/v1/findings?status=all"),
    {404, _} = req(post, "/api/v1/findings/" ++ binary_to_list(Id) ++ "/delete", #{}).

firewall() ->
    {200, #{<<"status">> := <<"executed">>}} =
        req(post, "/api/v1/firewall/block", #{ip => <<"198.51.100.77">>, hours => 2, reason => <<"seen scanning">>}),
    {200, #{<<"blocks">> := Bs, <<"verifications">> := []}} = req(get, "/api/v1/firewall"),
    [#{<<"direction">> := <<"in">>, <<"reason">> := <<"seen scanning">>}] = [B || #{<<"ip">> := <<"198.51.100.77">>} = B <- Bs],
    {409, #{<<"error">> := <<"lockout", _/binary>>}} = req(post, "/api/v1/firewall/block", #{ip => <<"127.0.0.1">>}),
    {400, #{<<"error">> := <<"not an IP address", _/binary>>}} = req(post, "/api/v1/firewall/block", #{ip => <<"x">>}),
    {200, #{<<"status">> := <<"executed">>}} = req(post, "/api/v1/firewall/unblock", #{ip => <<"198.51.100.77">>}),
    {200, #{<<"blocks">> := Bs2}} = req(get, "/api/v1/firewall"),
    [] = [B || #{<<"ip">> := <<"198.51.100.77">>} = B <- Bs2].

guard() ->
    {200, #{<<"kill_switch">> := true, <<"kill_switch_by">> := <<"owner">>}} = req(post, "/api/v1/guard/kill_switch_on"),
    {200, #{<<"kill_switch">> := true}} = req(get, "/api/v1/guard"),
    {200, #{<<"kill_switch">> := false}} = req(post, "/api/v1/guard/kill_switch_off"),
    {200, #{<<"paused">> := false}} = req(post, "/api/v1/guard/resume").

events() ->
    T = erlang:system_time(millisecond),
    E = fun(Ip, St, Msg) -> #{<<"class_uid">> => 3002, <<"category_uid">> => 3, <<"activity_id">> => 1, <<"status_id">> => St,
                              <<"severity_id">> => 1, <<"type_uid">> => 300201, <<"time">> => T, <<"message">> => Msg,
                              <<"src_endpoint">> => #{<<"ip">> => Ip}, <<"user">> => #{<<"name">> => <<"root">>},
                              <<"metadata">> => #{<<"version">> => <<"1.9.0">>, <<"product">> => #{<<"name">> => <<"Antodon">>}},
                              <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => <<"ssh">>}}} end,
    {ok, _} = evstore:append([E(<<"203.0.113.60">>, 2, <<"Failed password for root">>),
                              E(<<"203.0.113.60">>, 1, <<"Accepted password for root">>),
                              E(<<"203.0.113.61">>, 2, <<"Failed password for root">>)]),
    ok = evstore:seal(),
    {200, #{<<"events">> := Two}} = req(get, "/api/v1/events?ip=203.0.113.60&minutes=10"),
    2 = length(Two),
    {200, #{<<"events">> := [#{<<"message">> := <<"Failed password for root">>}]}} =
        req(get, "/api/v1/events?ip=203.0.113.60&outcome=failure"),
    {200, #{<<"events">> := Fails}} = req(get, "/api/v1/events?class=authentication&outcome=failure&text=Failed"),
    ?assert(length(Fails) >= 2).

audit() ->
    {200, #{<<"records">> := Rs}} = req(get, "/api/v1/audit?limit=1000"),
    Actions = [A || #{<<"action">> := A} <- Rs],
    [?assert({A, lists:member(A, Actions)} =:= {A, true})
     || A <- [<<"finding.verdict">>, <<"action.executed">>, <<"action.failed">>, <<"kill_switch.on">>, <<"kill_switch.off">>]],
    [#{<<"actor">> := <<"owner">>, <<"data">> := #{<<"verdict">> := <<"false_positive">>}} | _] =
        [R || #{<<"action">> := <<"finding.verdict">>} = R <- Rs],
    [#{<<"hash">> := H} | _] = Rs,
    ?assertEqual(64, byte_size(H)),
    {200, #{<<"ok">> := true, <<"records">> := N}} = req(post, "/api/v1/audit/verify"),
    ?assertEqual(length(Rs), N).

json_safe_test() ->
    ?assertEqual(#{a => [1, <<"b">>], <<"h">> => <<"ff00">>, <<"{1,2}">> => [1, 2]},
                 antodon_handler:json_safe(#{a => {1, <<"b">>}, <<"h">> => <<255, 0>>, {1, 2} => {1, 2}})).
