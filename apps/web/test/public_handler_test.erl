%%% public_handler_test.erl — an instance's public chat over HTTP: only for a
%%% profile that enables it; a question runs as public (read-only tools,
%%% nothing learned, its own conversation); the answer carries no internals;
%%% visitors are rate limited; documents only where uploads are on; the
%%% tools a public request may use.
-module(public_handler_test).
-include_lib("eunit/include/eunit.hrl").

-define(L, public_handler_test_listener).

public_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(Port) -> [{N, fun() -> F(Port) end} || {N, F} <- [
        {"no public chat unless the profile enables it", fun off/1},
        {"the chat's title, greeting and examples", fun info/1},
        {"a question runs as public and answers only the reply", fun ask/1},
        {"a visitor asking too fast is told to wait", fun limited/1},
        {"documents only where uploads are on", fun documents/1},
        {"a client cannot choose its identity with X-Forwarded-For", fun forwarded_for/1},
        {"a public request may use only the tools that read", fun safe_tools/1}]] end}.

setup() ->
    %% the tests' requests come as from a proxy on this machine
    os:putenv("EAGENT_TRUSTED_PROXIES", "127.0.0.1"),
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/public_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    os:putenv("AGENTS_PROFILES_DIR", Dir),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    [catch gen_server:stop(N) || N <- [agent_tools, device_metrics, device_profiles, eagent_jobs, eagent_limits],
                                  whereis(N) =/= undefined],
    [begin {ok, P} = F(), unlink(P) end || F <- [fun() -> agent_tools:start_link(#{}) end, fun device_metrics:start_link/0,
                                                 fun device_profiles:start_link/0, fun eagent_jobs:start_link/0,
                                                 fun eagent_limits:start_link/0]],
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"open-one">>, <<"name">> => <<"Open">>, <<"kind">> => <<"software">>,
                                            <<"public">> => #{<<"enabled">> => true, <<"title">> => <<"Ask me">>,
                                                              <<"greeting">> => <<"Hello">>, <<"uploads">> => true,
                                                              <<"examples">> => [<<"What can you do?">>]}}),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"closed-one">>, <<"name">> => <<"Closed">>, <<"kind">> => <<"software">>}),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"no-uploads">>, <<"name">> => <<"No uploads">>, <<"kind">> => <<"software">>,
                                            <<"public">> => #{<<"enabled">> => true}}),
    meck:new(eagent_chat, [passthrough, no_link]),
    meck:expect(eagent_chat, chat, fun(_Id, Msg, Opts) ->
        ets:insert(public_test_calls, {last, Msg, Opts}),
        {ok, #{reply => <<"An answer.">>, path => deep, duration_ms => 1234, run_id => <<"secret-run">>,
               phase_trace => [#{phase => reason}], procedure => null}} end),
    meck:new(vector_knowledge_store, [passthrough, no_link]),
    meck:expect(vector_knowledge_store, ingest, fun(_D, N, _T, _O) -> {ok, #{chunks => 2, source => N}} end),
    meck:expect(vector_knowledge_store, sources, fun(_D) -> {ok, [#{<<"source">> => <<"notes.md">>, <<"chunks">> => 2}]} end),
    ets:new(public_test_calls, [named_table, public]),
    Routes = [{"/api/public/:id", public_handler, []}, {"/api/public/:id/:action", public_handler, []},
              {"/api/public/:id/:action/:job", public_handler, []}],
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', Routes}])}}),
    ranch:get_port(?L).

cleanup(_) ->
    os:unsetenv("EAGENT_TRUSTED_PROXIES"),
    cowboy:stop_listener(?L),
    meck:unload(),
    ets:delete(public_test_calls).

req(Port, Method, Path, Body, Hdrs) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    R = case Body of
        undefined -> httpc:request(Method, {Url, Hdrs}, [], [{body_format, binary}]);
        _ -> httpc:request(Method, {Url, Hdrs, "application/json", jsx:encode(Body)}, [], [{body_format, binary}])
    end,
    {ok, {{_, Code, _}, _, B}} = R,
    {Code, case B of <<>> -> #{}; _ -> jsx:decode(B, [return_maps]) end}.

req(Port, Method, Path, Body) -> req(Port, Method, Path, Body, [{"x-forwarded-for", "10.0.0.7"}]).

off(Port) ->
    ?assertMatch({404, _}, req(Port, get, "/api/public/closed-one", undefined)),
    ?assertMatch({404, _}, req(Port, post, "/api/public/closed-one/ask", #{message => <<"hi">>})),
    ?assertMatch({404, _}, req(Port, get, "/api/public/nobody", undefined)).

info(Port) ->
    {200, I} = req(Port, get, "/api/public/open-one", undefined),
    ?assertMatch(#{<<"title">> := <<"Ask me">>, <<"greeting">> := <<"Hello">>, <<"uploads">> := true,
                   <<"examples">> := [<<"What can you do?">>]}, I),
    ?assertNot(maps:is_key(<<"instructions">>, I)).

ask(Port) ->
    {202, #{<<"job_id">> := Job}} = req(Port, post, "/api/public/open-one/ask", #{message => <<"Hello there">>, conversation => <<"c1">>}),
    Done = wait(Port, Job, 50),
    ?assertEqual(#{<<"status">> => <<"done">>, <<"reply">> => <<"An answer.">>, <<"path">> => <<"deep">>,
                   <<"seconds">> => 1.2}, Done),
    [{last, <<"Hello there">>, Opts}] = ets:lookup(public_test_calls, last),
    ?assertMatch(#{requester := <<"public">>, work := #{public := true}, conversation := <<"public:", _/binary>>}, Opts),
    %% another visitor never sees this one's question
    ?assertMatch({404, _}, req(Port, get, "/api/public/open-one/jobs/" ++ binary_to_list(Job), undefined, [{"x-forwarded-for", "10.0.0.8"}])),
    %% an empty or a too long question
    ?assertMatch({400, _}, req(Port, post, "/api/public/open-one/ask", #{message => <<>>})),
    ?assertMatch({400, _}, req(Port, post, "/api/public/open-one/ask", #{message => binary:copy(<<"x">>, 2001)})).

wait(_Port, _Job, 0) -> error(no_answer);
wait(Port, Job, N) ->
    case req(Port, get, "/api/public/open-one/jobs/" ++ binary_to_list(Job), undefined) of
        {200, #{<<"status">> := <<"running">>}} -> timer:sleep(50), wait(Port, Job, N - 1);
        {200, J} -> J
    end.

limited(Port) ->
    H = [{"x-forwarded-for", "10.9.9.9"}],
    Codes = [element(1, req(Port, get, "/api/public/open-one/documents", undefined, H)) || _ <- lists:seq(1, 22)],
    ?assertEqual(20, length([C || C <- Codes, C =:= 200])),
    ?assertEqual(429, lists:last(Codes)).

documents(Port) ->
    {200, #{<<"documents">> := [#{<<"source">> := <<"notes.md">>}]}} = req(Port, get, "/api/public/open-one/documents", undefined),
    ?assertMatch({200, #{<<"name">> := <<"notes.md">>, <<"chunks">> := 2}},
                 req(Port, post, "/api/public/open-one/documents", #{name => <<"notes.md">>, text => <<"# Notes\n\nThe gate code is in the manual.">>})),
    ?assertMatch({404, _}, req(Port, post, "/api/public/no-uploads/documents", #{name => <<"a.md">>, text => <<"x">>})),
    ?assertMatch({404, _}, req(Port, get, "/api/public/closed-one/documents", undefined)).

safe_tools(_) ->
    [?assert(agent_tools:public_safe(T)) || T <- [device_metrics, knowledge_base_retrieval, calculate, run_code]],
    [?assertNot(agent_tools:public_safe(T)) || T <- [device_api, ask_owner, notify_owner, follow_up, remember]],
    put(eagent_public, true),
    try
        ?assertEqual({error, <<"not available in a public chat">>}, agent_tools:execute_tool(device_api, #{})),
        ?assertMatch({ok, _}, agent_tools:execute_tool(calculate, #{<<"expression">> => <<"2 + 2">>}))
    after erase(eagent_public)
    end.

forwarded_for(Port) ->
    Codes = fun(Hdrs) -> [element(1, req(Port, get, "/api/public/open-one/documents", undefined, Hdrs)) || _ <- lists:seq(1, 21)] end,
    %% behind the trusted proxy, an address the client puts in front of the
    %% proxy's own is ignored: these are all one visitor, 10.4.4.4
    Spoofed = Codes([{"x-forwarded-for", "1.1.1." ++ integer_to_list(rand:uniform(250)) ++ ", 10.4.4.4"}]),
    ?assertEqual(429, lists:last(Spoofed)),
    %% from a connection no proxy setting trusts, the header counts for
    %% nothing: the request is the connection's own address's
    os:unsetenv("EAGENT_TRUSTED_PROXIES"),
    try
        Used = fun(V) -> maps:get(used, maps:get(requests, eagent_limits:usage(V))) end,
        {Local, Fake} = {Used(<<"public:127.0.0.1">>), Used(<<"public:9.9.9.9">>)},
        _ = req(Port, get, "/api/public/open-one/documents", undefined, [{"x-forwarded-for", "9.9.9.9"}]),
        ?assertEqual({Local + 1, Fake}, {Used(<<"public:127.0.0.1">>), Used(<<"public:9.9.9.9">>)})
    after
        os:putenv("EAGENT_TRUSTED_PROXIES", "127.0.0.1")
    end.
