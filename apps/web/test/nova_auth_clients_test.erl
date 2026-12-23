%%% nova_auth_clients_test.erl — client tokens: another team's service
%%% reaches only its own instances (id prefix), with tools that cannot reach
%%% beyond them.
-module(nova_auth_clients_test).
-include_lib("eunit/include/eunit.hrl").

-define(L, nova_auth_clients_test_listener).
-define(MASTER, "master-token-0123456789abcdef0123456789").
-define(CLIENT, "client-token-tu-0123456789abcdef0123456789").
-define(METRICS, "metrics-token-0123456789abcdef0123456789").

allowed_test() ->
    A = fun(M, P) -> nova_auth:client_allowed(M, P, <<"tu-">>) end,
    ?assert(A(<<"GET">>, <<"/api/profiles">>)),
    ?assertNot(A(<<"POST">>, <<"/api/profiles">>)),
    ?assert(A(<<"PUT">>, <<"/api/profiles/tu-vend-01">>)),
    ?assert(A(<<"POST">>, <<"/api/profiles/tu-vend-01/chat">>)),
    ?assertNot(A(<<"POST">>, <<"/api/profiles/ex-pump/chat">>)),
    ?assertNot(A(<<"PUT">>, <<"/api/profiles/tu-">>)),           %% the bare prefix is not an id
    ?assert(A(<<"POST">>, <<"/api/devices/tu-vend-01/metrics">>)),
    ?assertNot(A(<<"POST">>, <<"/api/devices/ex-pump/metrics">>)),
    %% the direct tools are the operator's: no client token runs Lean or the sandbox
    ?assertNot(A(<<"POST">>, <<"/api/eagents/prove">>)),
    ?assertNot(A(<<"POST">>, <<"/api/eagents/run_code">>)),
    ?assert(A(<<"POST">>, <<"/api/knowledge/vector/ingest">>)),
    ?assertNot(A(<<"GET">>, <<"/api/knowledge/vector/domains">>)),
    ?assert(A(<<"GET">>, <<"/api/eagents/alerts">>)),
    ?assertNot(A(<<"POST">>, <<"/api/eagents/approvals/a1/approve">>)),
    ?assertNot(A(<<"POST">>, <<"/api/eagents/examples/dosing-line/install">>)),
    ?assertNot(A(<<"GET">>, <<"/ws/sandbox">>)),
    ?assertNot(A(<<"POST">>, <<"/api/ncm/translate_de_en">>)).

query_test_() ->
    {setup,
     fun() -> {ok, _} = application:ensure_all_started(cowboy), ok end,
     fun(_) -> ok end,
     [?_assert(qok(<<"/api/eagents/alerts">>, <<"instance=tu-vend-01">>)),
      ?_assert(qok(<<"/api/eagents/alerts">>, <<"">>)),                    %% the handler keeps to tu-
      ?_assertNot(qok(<<"/api/eagents/runs">>, <<"instance=ex-pump">>)),
      ?_assert(qok(<<"/api/eagents/stats">>, <<"window=24h">>)),
      ?_assert(qok(<<"/api/eagents/map">>, <<"">>)),
      ?_assert(qok(<<"/api/profiles/tu-x">>, <<"">>))]}.

%% client_query_ok/3 through a request map as cowboy builds it
qok(Path, Qs) ->
    Req = #{path => Path, qs => Qs, method => <<"GET">>, headers => #{}},
    nova_auth:client_query_ok(Path, Req, <<"tu-">>).

http_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [fun scoped/0, fun profile_rules/0, fun attribution/0, fun v1/0, fun metrics/0,
                     fun push_and_timeline/0, fun team_view/0, fun home_signin/0, fun login_page/0, fun gitea_sign_in/0] end}.

setup() ->
    os:putenv("AGENTS_API_TOKEN", ?MASTER),
    os:putenv("AGENTS_CLIENT_TOKENS", "techupgrade:tu-:" ?CLIENT ",bad-entry"),
    os:putenv("AGENTS_CLIENT_API_URLS", "http://10.20.0."),
    os:putenv("AGENTS_METRICS_TOKEN", ?METRICS),
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/clients_" ++ integer_to_list(erlang:unique_integer([positive]))),
    os:putenv("AGENTS_PROFILES_DIR", filename:join(Dir, "profiles")),
    os:putenv("AGENTS_STATS_DIR", filename:join(Dir, "stats")),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    Pids = [begin {ok, P} = F(), unlink(P), P end
            || F <- [fun() -> agent_tools:start_link(#{}) end, fun agent_supervisor:start_link/0,
                     fun device_profiles:start_link/0, fun eagent_approvals:start_link/0,
                     fun eagent_client_urls:start_link/0, fun eagent_events:start_link/0,
                     fun eagent_webhooks:start_link/0, fun eagent_stats:start_link/0,
                     fun eagent_monitor:start_link/0, fun eagent_sessions:start_link/0]],
    ok = nova_auth:init_token(),
    %% the service's routes and middlewares (nova_frontend_sup)
    Dispatch = cowboy_router:compile(eagent_router:dispatch()),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => Dispatch},
                                   middlewares => [eagent_api_v1, nova_auth, cowboy_router, cowboy_handler]}),
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    cowboy:stop_listener(?L),
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    catch gen_server:stop(eagent_sessions),      %% gitea_sign_in restarts it
    [os:unsetenv(V) || V <- ["AGENTS_API_TOKEN", "AGENTS_CLIENT_TOKENS", "AGENTS_CLIENT_API_URLS", "AGENTS_PROFILES_DIR", "AGENTS_METRICS_TOKEN",
                             "AGENTS_STATS_DIR"]],
    persistent_term:erase({nova_auth, clients}),
    file:del_dir_r(Dir).

scoped() ->
    {200, _} = req(?MASTER, put, "/api/profiles/ex-ours", #{name => <<"Ours">>}),
    {200, #{<<"profile">> := #{<<"id">> := <<"tu-vend-01">>}}} =
        req(?CLIENT, put, "/api/profiles/tu-vend-01", #{name => <<"Vending machine 01">>, kind => <<"device">>}),
    {403, #{<<"client">> := <<"techupgrade">>}} = req(?CLIENT, get, "/api/profiles/ex-ours"),
    {403, _} = req(?CLIENT, delete, "/api/profiles/ex-ours"),
    {401, _} = req("wrong-token-0123456789abcdef0123456789", get, "/api/profiles"),
    %% it lists only its own instances
    {200, #{<<"profiles">> := Listed}} = req(?CLIENT, get, "/api/profiles"),
    ?assertEqual([<<"tu-vend-01">>], [I || #{<<"id">> := I} <- Listed]),
    %% the operator sees everything
    {200, _} = req(?MASTER, get, "/api/profiles/tu-vend-01"),
    {200, #{<<"profiles">> := All}} = req(?MASTER, get, "/api/profiles"),
    ?assertEqual([<<"ex-ours">>, <<"tu-vend-01">>], lists:sort([I || #{<<"id">> := I} <- All])).

profile_rules() ->
    Put = fun(Extra) -> req(?CLIENT, put, "/api/profiles/tu-x", maps:merge(#{name => <<"X">>}, Extra)) end,
    {403, #{<<"field">> := <<"depends_on">>}} = Put(#{depends_on => [<<"ex-ours">>]}),
    {200, _} = Put(#{depends_on => [<<"tu-vend-01">>]}),
    {403, #{<<"field">> := <<"tools">>}} = Put(#{tools => [<<"http_request">>]}),
    {403, #{<<"field">> := <<"mcp_tools">>}} = Put(#{mcp_tools => [<<"fetch/*">>]}),
    {403, #{<<"field">> := <<"docs_domain">>}} = Put(#{docs_domain => <<"ex-ours">>}),
    {200, _} = Put(#{api_base_url => <<"http://10.20.0.15/api">>, tools => [<<"device_metrics">>]}),
    %% a URL the team may not call yet: the rest is saved, the URL waits
    %% for the operator; approved, the instance gets it and the team may use it
    {202, #{<<"profile">> := Saved, <<"api_base_url">> := #{<<"status">> := <<"waiting for the operator">>,
                                                            <<"approval">> := AId}}} =
        Put(#{api_base_url => <<"http://10.30.0.7/api">>}),
    ?assertNot(maps:is_key(<<"api_base_url">>, Saved)),
    {ok, #{kind := <<"api_url">>, client := <<"techupgrade">>}} = eagent_approvals:get(AId),
    {ok, #{status := <<"approved">>, applied := true}} = eagent_approvals:decide(AId, approve, <<"operator">>, null),
    {ok, #{<<"api_base_url">> := <<"http://10.30.0.7/api">>}} = device_profiles:get_profile(<<"tu-x">>),
    {200, _} = Put(#{api_base_url => <<"http://10.30.0.7/api/v2">>}).

attribution() ->
    %% no model here: the chat fails, but only after passing the scope check
    {S, _} = req(?CLIENT, post, "/api/profiles/tu-vend-01/chat", #{message => <<"hi">>}),
    ?assertNotEqual(403, S),
    ?assertNotEqual(401, S).

%% /api/v1: the same scoping; the description for clients too; earlier
%% paths point at their successor; unknown API paths answer JSON.
v1() ->
    {200, #{<<"profile">> := #{<<"id">> := <<"tu-v1">>}}} =
        req(?CLIENT, put, "/api/v1/instances/tu-v1", #{name => <<"V1">>}),
    {200, #{<<"profile">> := _}} = req(?CLIENT, get, "/api/v1/instances/tu-v1"),
    {403, _} = req(?CLIENT, get, "/api/v1/instances/ex-ours"),
    {200, _} = req(?CLIENT, get, "/api/v1/alerts"),                       %% scoped to tu- (team_view)
    {200, #{<<"openapi">> := _, <<"paths">> := #{<<"/api/v1/instances/{id}/chat">> := _}}} =
        req(?CLIENT, get, "/api/v1/openapi.json"),
    {401, _} = req("wrong-token-0123456789abcdef0123456789", get, "/api/v1/openapi.json"),
    {404, #{<<"error">> := <<"not found">>, <<"path">> := <<"/api/v1/nothing">>}} =
        req(?MASTER, get, "/api/v1/nothing"),
    Url = "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ "/api/profiles/tu-v1",
    {ok, {{_, 200, _}, H, _}} = httpc:request(get, {Url, [{"authorization", "Bearer " ?CLIENT}]}, [], []),
    ?assertEqual("true", proplists:get_value("deprecation", H)),
    ?assertEqual("</api/v1/instances/tu-v1>; rel=\"successor-version\"", proplists:get_value("link", H)),
    {200, _} = req(?CLIENT, delete, "/api/v1/instances/tu-v1").

%% /metrics: the operator or the metrics token; that token opens nothing else.
metrics() ->
    Get = fun(Token, Path) ->
              Url = "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ Path,
              {ok, {{_, S, _}, H, B}} = httpc:request(get, {Url, [{"authorization", "Bearer " ++ Token}]}, [], []),
              {S, proplists:get_value("content-type", H), B}
          end,
    {200, "text/plain" ++ _, Body} = Get(?METRICS, "/metrics"),
    ?assertNotEqual(nomatch, string:find(Body, "eagent_uptime_seconds")),
    {200, _, _} = Get(?MASTER, "/metrics"),
    {403, _, _} = Get(?CLIENT, "/metrics"),
    {401, _, _} = Get(?METRICS, "/api/v1/instances"),
    {401, _, _} = Get(?METRICS, "/api/v1/openapi.json").

%% webhooks and the timeline are scoped like everything else
push_and_timeline() ->
    {400, #{<<"field">> := <<"url">>}} = req(?CLIENT, post, "/api/v1/webhooks", #{url => <<"http://127.0.0.1:9/hook">>}),
    {201, #{<<"webhook">> := #{<<"id">> := Id, <<"secret">> := _}}} =
        req(?CLIENT, post, "/api/v1/webhooks", #{url => <<"http://10.20.0.15/hook">>, events => [<<"alert.opened">>]}),
    {200, #{<<"webhooks">> := [#{<<"id">> := Id} = H]}} = req(?CLIENT, get, "/api/v1/webhooks"),
    ?assertNot(maps:is_key(<<"secret">>, H)),
    %% the operator sees it; another team would not
    {200, #{<<"webhooks">> := [_ | _]}} = req(?MASTER, get, "/api/v1/webhooks"),
    {200, _} = req(?CLIENT, delete, "/api/v1/webhooks/" ++ binary_to_list(Id)),
    {200, #{<<"events">> := [#{<<"type">> := _} | _]}} = req(?CLIENT, get, "/api/v1/instances/tu-x/timeline"),
    {403, _} = req(?CLIENT, get, "/api/v1/instances/ex-ours/timeline").

%% the sign-in page: a browser opening a page unsigned is sent there (an API
%% client still gets 401); a token posted sets the cookie, a wrong one is
%% refused; "return" stays on this site; signing out clears the cookie
login_page() ->
    Base = "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)),
    Html = [{"accept", "text/html,application/xhtml+xml"}],
    {ok, {{_, 302, _}, H, _}} = httpc:request(get, {Base ++ "/eagents/instances.html?x=1", Html}, [{autoredirect, false}], []),
    ?assertEqual("/login?return=%2Feagents%2Finstances.html%3Fx%3D1", proplists:get_value("location", H)),
    {ok, {{_, 401, _}, _, _}} = httpc:request(get, {Base ++ "/api/v1/instances", []}, [], []),
    {ok, {{_, 200, _}, _, Page}} = httpc:request(get, {Base ++ "/login", Html}, [], []),
    ?assertNotEqual(nomatch, string:find(Page, "Sign in")),
    {ok, {{_, 200, _}, _, St}} = httpc:request(get, {Base ++ "/auth/status", []}, [], [{body_format, binary}]),
    ?assertEqual(#{<<"gitea">> => false}, json:decode(St)),
    Post = fun(Body) ->
               {ok, {{_, C, _}, Hs, B}} = httpc:request(post, {Base ++ "/auth/token", [], "application/json", json:encode(Body)},
                                                         [], [{body_format, binary}]),
               {C, proplists:get_value("set-cookie", Hs), json:decode(B)}
           end,
    {401, undefined, #{<<"error">> := _}} = Post(#{<<"token">> => <<"wrong-token-0123456789abcdef">>}),
    {200, Ck, #{<<"go">> := <<"/eagents/instances.html">>}} = Post(#{<<"token">> => <<?MASTER>>, <<"return">> => <<"/eagents/instances.html">>}),
    ?assertMatch("agents_token=" ?MASTER ++ _, Ck),
    ?assertNotEqual(nomatch, string:find(string:lowercase(Ck), "httponly")),
    %% a team's token signs in too; somewhere else is never where it goes
    {200, _, #{<<"go">> := <<"/eagents">>}} = Post(#{<<"token">> => <<?CLIENT>>, <<"return">> => <<"//evil.example/x">>}),
    {200, _, #{<<"go">> := <<"/eagents">>}} = Post(#{<<"token">> => <<?CLIENT>>, <<"return">> => <<"https://evil.example/">>}),
    {ok, {{_, 302, _}, H2, _}} = httpc:request(get, {Base ++ "/auth/logout", [{"cookie", "agents_token=" ?MASTER}]}, [{autoredirect, false}], []),
    ?assertEqual("/login?signed_out=1", proplists:get_value("location", H2)),
    ?assert(lists:any(fun({"set-cookie", "agents_token=;" ++ _}) -> true; (_) -> false end, H2)).

%% the operator's browser signs in at "/?token=..." (the dashboard's own
%% message says so): the cookie is set, and it opens the dashboard; "/" alone
%% only redirects, without a token (2026-11-28: #26 made "/" open and the
%% cookie was no longer set)
home_signin() ->
    Base = "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)),
    {ok, {{_, 302, _}, H, _}} = httpc:request(get, {Base ++ "/?token=" ?MASTER, []}, [{autoredirect, false}], []),
    Cookie = hd(string:split(proplists:get_value("set-cookie", H, ""), ";")),
    ?assertMatch("agents_token=" ++ _, Cookie),
    {ok, {{_, 200, _}, _, _}} = httpc:request(get, {Base ++ "/eagents", [{"cookie", Cookie}]}, [], []),
    {ok, {{_, 302, _}, H2, _}} = httpc:request(get, {Base ++ "/", []}, [{autoredirect, false}], []),
    ?assertEqual(undefined, proplists:get_value("set-cookie", H2)),
    %% a wrong token in "/" is refused, as anywhere else
    {ok, {{_, Code, _}, _, _}} = httpc:request(get, {Base ++ "/?token=wrong-token-0123456789", []}, [{autoredirect, false}], []),
    ?assert(Code =:= 401 orelse Code =:= 403).

%% a team's browser: its token once in the URL, then the cookie; the
%% dashboard's data keeps to its instances; decisions stay the operator's
team_view() ->
    Base = "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)),
    {ok, {{_, 302, _}, H, _}} = httpc:request(get, {Base ++ "/eagents?token=" ?CLIENT, []}, [{autoredirect, false}], []),
    "/eagents" = proplists:get_value("location", H),
    Cookie = hd(string:split(proplists:get_value("set-cookie", H), ";")),
    Get = fun(Path) ->
              {ok, {{_, S, _}, _, B}} = httpc:request(get, {Base ++ Path, [{"cookie", Cookie}]}, [], [{body_format, binary}]),
              {S, try json:decode(B) catch _:_ -> B end}
          end,
    {200, _} = Get("/eagents"),
    {200, #{<<"role">> := <<"client">>, <<"prefix">> := <<"tu-">>}} = Get("/api/v1/whoami"),
    {200, #{<<"instance">> := <<"tu-*">>, <<"instances">> := Insts}} = Get("/api/v1/stats"),
    ?assert(lists:all(fun(#{<<"id">> := <<"tu-", _/binary>>}) -> true; (_) -> false end, Insts)),
    {200, #{<<"alerts">> := _}} = Get("/api/v1/alerts?status=all"),
    {403, _} = Get("/api/v1/alerts?instance=ex-ours"),
    {403, _} = Get("/sandbox"),
    {403, _} = Get("/api/v1/tools"),
    {200, #{<<"role">> := <<"operator">>}} = req(?MASTER, get, "/api/v1/whoami"),
    %% a client token in the URL of anything but a page visit is checked as the client
    {ok, {{_, 403, _}, _, _}} = httpc:request(post, {Base ++ "/api/v1/approvals/a1/approve?token=" ?CLIENT, [],
                                                     "application/json", "{}"}, [], []).

%% signing in with Gitea: the listed account gets a session; others a 403
gitea_sign_in() ->
    ok = fake_gitea:start(),
    Base = "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)),
    [os:putenv(K, V) || {K, V} <- [{"EAGENT_GITEA_URL", fake_gitea:url()}, {"EAGENT_GITEA_CLIENT_ID", "test-id"},
                                   {"EAGENT_GITEA_CLIENT_SECRET", "test-secret"}, {"EAGENT_PUBLIC_URL", Base},
                                   {"AGENTS_GITEA_USERS", "ops:,anna:techupgrade"}]],
    try
        Get = fun(Path, Hdrs) ->
                  {ok, {{_, S, _}, H, B}} = httpc:request(get, {Base ++ Path, Hdrs}, [{autoredirect, false}], [{body_format, binary}]),
                  {S, H, B}
              end,
        %% a browser goes to the sign-in page, which offers Gitea
        {302, H0, _} = Get("/eagents", [{"accept", "text/html"}]),
        "/login?return=%2Feagents" = proplists:get_value("location", H0),
        {200, _, St} = Get("/auth/status", []),
        ?assertEqual(#{<<"gitea">> => true}, json:decode(St)),
        %% to Gitea, with a state
        {302, H1, _} = Get("/auth/login?return=/eagents", []),
        Loc = proplists:get_value("location", H1),
        ?assertEqual(0, string:str(Loc, fake_gitea:url() ++ "/login/oauth/authorize?") - 1),
        StateOf = fun(L) -> proplists:get_value("state", uri_string:dissect_query(lists:nth(2, string:split(L, "?")))) end,
        State = StateOf(Loc),
        %% back from Gitea as "ops": a session, then the operator's rights, named
        {302, H2, _} = Get("/auth/callback?state=" ++ State ++ "&code=code-ops", []),
        "/eagents" = proplists:get_value("location", H2),
        Cookie = hd(string:split(proplists:get_value("set-cookie", H2), ";")),
        {200, _, W} = Get("/api/v1/whoami", [{"cookie", Cookie}]),
        ?assertMatch(#{<<"role">> := <<"operator">>, <<"person">> := <<"ops">>}, json:decode(W)),
        %% the state is used once
        {400, _, _} = Get("/auth/callback?state=" ++ State ++ "&code=code-ops", []),
        %% an account not listed may not sign in
        {302, H3, _} = Get("/auth/login", []),
        S3 = StateOf(proplists:get_value("location", H3)),
        {403, _, _} = Get("/auth/callback?state=" ++ S3 ++ "&code=code-mallory", []),
        %% a team's person: the team's scope, and may decide
        {302, H4, _} = Get("/auth/login", []),
        S4 = StateOf(proplists:get_value("location", H4)),
        {302, H5, _} = Get("/auth/callback?state=" ++ S4 ++ "&code=code-anna", []),
        C5 = hd(string:split(proplists:get_value("set-cookie", H5), ";")),
        {200, _, W5} = Get("/api/v1/whoami", [{"cookie", C5}]),
        ?assertMatch(#{<<"role">> := <<"client">>, <<"prefix">> := <<"tu-">>, <<"person">> := <<"anna">>,
                       <<"may_decide">> := true}, json:decode(W5)),
        {403, _, _} = Get("/api/v1/instances/ex-ours", [{"cookie", C5}]),
        %% sessions are kept: a restart signs nobody out
        ok = gen_server:stop(eagent_sessions),
        {ok, P2} = eagent_sessions:start_link(), unlink(P2),
        {200, _, W6} = Get("/api/v1/whoami", [{"cookie", C5}]),
        ?assertMatch(#{<<"person">> := <<"anna">>, <<"prefix">> := <<"tu-">>}, json:decode(W6)),
        %% signing out ends the session
        {302, _, _} = Get("/auth/logout", [{"cookie", Cookie}]),
        {401, _, _} = Get("/api/v1/whoami", [{"cookie", Cookie}])
    after
        fake_gitea:stop(),
        [os:unsetenv(K) || K <- ["EAGENT_GITEA_URL", "EAGENT_GITEA_CLIENT_ID", "EAGENT_GITEA_CLIENT_SECRET",
                                 "EAGENT_PUBLIC_URL", "AGENTS_GITEA_USERS"]]
    end.

req(Token, Method, Path) -> req(Token, Method, Path, undefined).
req(Token, Method, Path, Body) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ Path,
    H = [{"authorization", "Bearer " ++ Token}],
    R = case Body of
        undefined -> {Url, H};
        _ -> {Url, H, "application/json", jsx:encode(Body)}
    end,
    {ok, {{_, Status, _}, _, Resp}} = httpc:request(Method, R, [], [{body_format, binary}]),
    {Status, case Resp of <<>> -> #{}; _ -> try jsx:decode(Resp, [return_maps]) catch _:_ -> #{} end end}.
