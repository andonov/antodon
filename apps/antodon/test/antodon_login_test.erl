%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_login_test.erl — the owner's sign-in through the real listener:
%% set up with the operator token, signed in with password and code, a
%% session cookie that opens the console, sign-out, lock, safe returns.
-module(antodon_login_test).
-include_lib("eunit/include/eunit.hrl").

-define(L, antodon_login_test).
-define(TOKEN, "login-test-token-0123456789abcdef").
-define(PW, <<"a long enough password">>).

safe_return_test() ->
    [?assertEqual({In, Want}, {In, antodon_login_handler:safe_return(In)}) || {In, Want} <- [
        {<<"/antodon">>, <<"/antodon">>}, {<<"/antodon?status=all">>, <<"/antodon?status=all">>},
        {<<"//evil.example/x">>, <<"/antodon">>}, {<<"https://evil.example">>, <<"/antodon">>},
        {<<"/\\evil.example">>, <<"/antodon">>}, {<<"/a\"><script>">>, <<"/antodon">>},
        {<<"/x\r\nSet-Cookie: a=b">>, <<"/antodon">>}, {undefined, <<"/antodon">>}, {<<>>, <<"/antodon">>}]].

login_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [
        {"before an owner: the token sign-in page; owner sign-in says so", fun before_owner/0},
        {"set up with the operator token", fun set_up/0},
        {"a browser without a session goes to the sign-in page", fun redirect/0},
        {"sign in: the cookie opens the console, named", fun sign_in/0},
        {"a session cannot change the owner", fun session_cannot_set/0},
        {"sign out ends the session", fun sign_out/0},
        {"five failures lock sign-in", fun locked/0}
    ] end}.

setup() ->
    %% Antodon's tools, approval kind and profile sections (antodon_ext, eAgent 0.6.0)
    ok = eagent_ext:register(antodon_ext),
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/login_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    os:putenv("AGENTS_API_TOKEN", ?TOKEN),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    Start = fun(M, F) ->
                case whereis(M) of undefined -> ok; Old -> catch gen_server:stop(Old) end,
                {ok, P} = F(), unlink(P), P
            end,
    Pids = [Start(eagent_sessions, fun eagent_sessions:start_link/0),
            Start(antodon_owner, fun() -> antodon_owner:start_link(#{dir => Dir, rounds => 1000, clock => fun clock/0}) end),
            Start(respond_guard, fun() -> respond_guard:start_link(#{dir => Dir}) end)],
    ok = nova_auth:init_token(),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile(eagent_router:dispatch())},
                                   middlewares => [eagent_api_v1, nova_auth, cowboy_router, cowboy_handler]}),
    persistent_term:put({?MODULE, port}, ranch:get_port(?L)),
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    cowboy:stop_listener(?L),
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    os:unsetenv("AGENTS_API_TOKEN"),
    file:del_dir_r(Dir).

clock() -> persistent_term:get({?MODULE, clock}, 1_800_000_000_000).
tick() -> persistent_term:put({?MODULE, clock}, clock() + 30_000).
code() ->
    {ok, Sec} = antodon_totp:unbase32(persistent_term:get({?MODULE, secret})),
    antodon_totp:code(Sec, antodon_totp:step(clock() div 1000)).

url(P) -> "http://127.0.0.1:" ++ integer_to_list(persistent_term:get({?MODULE, port})) ++ P.

http(Method, Path, Headers, Body) ->
    R = case Body of none -> {url(Path), Headers}; {T, B} -> {url(Path), Headers, T, B} end,
    {ok, {{_, St, _}, H, RB}} = httpc:request(Method, R, [{autoredirect, false}], [{body_format, binary}]),
    {St, H, case proplists:get_value("content-type", H) of "application/json" ++ _ -> jsx:decode(RB, [return_maps]); _ -> RB end}.

api(Method, Path, Body) ->
    http(Method, Path, [{"authorization", "Bearer " ++ ?TOKEN}],
         case Body of none -> none; M -> {"application/json", jsx:encode(M)} end).

login(Name, Pw, Code) ->
    http(post, "/auth/owner/login", [], {"application/json", jsx:encode(#{name => Name, password => Pw, code => Code})}).

with_cookie(C, Method, Path, Body) ->
    http(Method, Path, [{"cookie", C}, {"accept", "application/json"}],
         case Body of none -> none; M -> {"application/json", jsx:encode(M)} end).

browser() -> [{"accept", "text/html,application/xhtml+xml"}].

%% -- tests ----------------------------------------------------------------------

before_owner() ->
    %% a browser goes to the token sign-in page (eagent's), then back
    {302, H, _} = http(get, "/antodon", browser(), none),
    ?assertEqual("/login?return=%2Fantodon", proplists:get_value("location", H)),
    {503, _, #{<<"error">> := <<"no owner is set up yet", _/binary>>}} = login(<<"anto">>, ?PW, <<"123456">>),
    {200, _, #{<<"configured">> := false}} = api(get, "/api/v1/owner", none).

set_up() ->
    {400, _, _} = api(post, "/api/v1/owner/begin", #{name => <<"anto">>, password => <<"short">>}),
    {200, _, #{<<"secret">> := Sec, <<"uri">> := <<"otpauth://totp/", _/binary>>}} =
        api(post, "/api/v1/owner/begin", #{name => <<"anto">>, password => ?PW}),
    persistent_term:put({?MODULE, secret}, Sec),
    Wrong = case code() of <<"000000">> -> <<"111111">>; _ -> <<"000000">> end,
    {400, _, _} = api(post, "/api/v1/owner/confirm", #{code => Wrong}),
    {200, _, #{<<"configured">> := true}} = api(post, "/api/v1/owner/confirm", #{code => code()}),
    {200, _, #{<<"configured">> := true, <<"name">> := <<"anto">>}} = api(get, "/api/v1/owner", none).

redirect() ->
    {302, H, _} = http(get, "/antodon?x=1", browser(), none),
    ?assertEqual("/auth/owner/login?return=%2Fantodon%3Fx%3D1", proplists:get_value("location", H)),
    %% an API client still gets JSON 401, not a page
    {401, _, _} = http(get, "/api/v1/overview", [{"accept", "application/json"}], none),
    %% the sign-in page itself, with its headers
    {200, PH, Page} = http(get, "/auth/owner/login?return=%2Fantodon%2F%23x", browser(), none),
    ?assertNotEqual(nomatch, binary:match(Page, <<"one-time-code">>)),
    "DENY" = proplists:get_value("x-frame-options", PH),
    "default-src 'none'" ++ _ = proplists:get_value("content-security-policy", PH),
    %% an unsafe return is not written into the page
    {200, _, Page2} = http(get, "/auth/owner/login?return=%2F%2Fevil.example", browser(), none),
    ?assertEqual(nomatch, binary:match(Page2, <<"evil.example">>)).

sign_in() ->
    tick(),
    {401, _, _} = login(<<"anto">>, <<"wrong password here">>, code()),
    {415, _, _} = http(post, "/auth/owner/login", [], {"text/plain", jsx:encode(#{name => <<"anto">>, password => ?PW, code => code()})}),
    {200, H, #{<<"signed_in">> := <<"anto">>}} = login(<<"anto">>, ?PW, code()),
    Cookie = proplists:get_value("set-cookie", H),
    ?assertMatch("eagent_session=" ++ _, Cookie),
    [?assertNotEqual(nomatch, string:find(string:lowercase(Cookie), A)) || A <- ["httponly", "samesite=strict", "path=/"]],
    [Pair | _] = string:split(Cookie, ";"),
    persistent_term:put({?MODULE, cookie}, Pair),
    %% the cookie alone opens the console's API, and names the owner
    {200, _, #{<<"signed_in">> := <<"anto">>}} = with_cookie(Pair, get, "/api/v1/overview", none),
    {200, _, #{<<"kill_switch_by">> := <<"anto">>}} = with_cookie(Pair, post, "/api/v1/guard/kill_switch_on", #{}),
    {200, _, #{<<"kill_switch">> := false}} = with_cookie(Pair, post, "/api/v1/guard/kill_switch_off", #{}),
    %% and the page
    {200, _, _} = http(get, "/antodon", [{"cookie", Pair} | browser()], none).

session_cannot_set() ->
    Pair = persistent_term:get({?MODULE, cookie}),
    {403, _, _} = with_cookie(Pair, post, "/api/v1/owner/begin", #{name => <<"mallory">>, password => <<"another long password">>}),
    {200, _, #{<<"name">> := <<"anto">>}} = api(get, "/api/v1/owner", none).

sign_out() ->
    Pair = persistent_term:get({?MODULE, cookie}),
    {200, H, #{<<"signed_out">> := true}} = with_cookie(Pair, post, "/auth/owner/logout", #{}),
    "eagent_session=;" ++ _ = proplists:get_value("set-cookie", H),
    %% the old cookie is dead on the server, not just in the browser
    {401, _, _} = with_cookie(Pair, get, "/api/v1/overview", none).

locked() ->
    tick(),
    %% five failures in a row (the sign-in before reset the count); then even the right ones wait
    [{401, _, _} = login(<<"anto">>, <<"wrong password here">>, <<"000000">>) || _ <- lists:seq(1, 5)],
    {423, _, #{<<"retry_after_s">> := S}} = login(<<"anto">>, ?PW, code()),
    ?assert(S > 800).
