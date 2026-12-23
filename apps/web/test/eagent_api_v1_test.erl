%%% eagent_api_v1_test.erl — the versioned API: /api/v1 paths map onto the
%%% handlers, and the OpenAPI description (priv/openapi.json) matches the
%%% router both ways.
-module(eagent_api_v1_test).
-include_lib("eunit/include/eunit.hrl").

internal_test() ->
    ?assertEqual({ok, <<"/api/profiles">>}, eagent_api_v1:internal(<<"/api/v1/instances">>)),
    ?assertEqual({ok, <<"/api/profiles/tu-x/chat">>}, eagent_api_v1:internal(<<"/api/v1/instances/tu-x/chat">>)),
    ?assertEqual({ok, <<"/api/knowledge/vector/search">>}, eagent_api_v1:internal(<<"/api/v1/knowledge/search">>)),
    ?assertEqual({ok, <<"/api/eagents/alerts">>}, eagent_api_v1:internal(<<"/api/v1/alerts">>)),
    ?assertEqual({ok, <<"/api/eagents/approvals/a1/approve">>}, eagent_api_v1:internal(<<"/api/v1/approvals/a1/approve">>)),
    ?assertEqual({ok, <<"/api/v2/sandbox/examples/x/run">>}, eagent_api_v1:internal(<<"/api/v1/sandbox/examples/x/run">>)),
    ?assertEqual({ok, <<"/api/health">>}, eagent_api_v1:internal(<<"/api/v1/health">>)),
    ?assertEqual(none, eagent_api_v1:internal(<<"/api/v1/openapi.json">>)),
    ?assertEqual(none, eagent_api_v1:internal(<<"/api/v1/nothing">>)),
    ?assertEqual(none, eagent_api_v1:internal(<<"/api/profiles">>)).

public_test() ->
    ?assertEqual({ok, <<"/api/v1/instances/tu-x">>}, eagent_api_v1:public(<<"/api/profiles/tu-x">>)),
    ?assertEqual({ok, <<"/api/v1/stats">>}, eagent_api_v1:public(<<"/api/eagents/stats">>)),
    ?assertEqual({ok, <<"/api/v1/knowledge/d/stats">>}, eagent_api_v1:public(<<"/api/knowledge/vector/d/stats">>)),
    ?assertEqual(none, eagent_api_v1:public(<<"/api/profilesx">>)),      %% whole segments only
    ?assertEqual(none, eagent_api_v1:public(<<"/api/v1/instances">>)),
    ?assertEqual(none, eagent_api_v1:public(<<"/eagents">>)).

%% Every path in the description reaches a real handler.
spec_paths_route_test() ->
    %% the console's routes are Antodon's extension's (antodon_ext, eAgent 0.6.0),
    %% the Messenger's antodon_messenger_ext's: as in Antodon's sys.config
    antodon_extensions(),
    try spec_paths_route() after default_extensions() end.

spec_paths_route() ->
    Dispatch = cowboy_router:compile(eagent_router:dispatch()),
    [begin
         Path = fill(P),
         Internal = case eagent_api_v1:internal(Path) of {ok, I} -> I; none -> Path end,
         ?assertNotEqual({P, api_not_found_handler}, {P, handler(Dispatch, Internal)})
     end || P <- spec_paths()].

%% Every API route is reached by some path in the description.
routes_are_described_test() ->
    antodon_extensions(),
    try routes_are_described() after default_extensions() end.

routes_are_described() ->
    Reached = [I || P <- spec_paths(),
                    {ok, I} <- [eagent_api_v1:internal(fill(P))]],
    Missing = [R || {R, _, _} <- eagent_router:routes(),
                    lists:prefix("/api/", R), R =/= "/api/[...]", R =/= "/api/v1/openapi.json",
                    not lists:any(fun(I) -> matches(R, I) end, Reached)],
    ?assertEqual([], Missing).

%% -- helpers ----------------------------------------------------------------

spec_paths() ->
    File = filename:join(code:priv_dir(web), "openapi.json"),
    {ok, Bin} = file:read_file(File),
    #{<<"paths">> := Paths} = jsx:decode(Bin, [return_maps]),
    maps:keys(Paths).

%% {param} → a sample value
fill(P) -> re:replace(P, "\\{[^}]+\\}", "x1", [global, {return, binary}]).

%% A route pattern (":x" any segment) matches a path.
matches(Route, Path) ->
    Rs = string:lexemes(Route, "/"), Ps = string:lexemes(binary_to_list(Path), "/"),
    length(Rs) =:= length(Ps) andalso
        lists:all(fun({[$: | _], _}) -> true; ({A, B}) -> A =:= B end, lists:zip(Rs, Ps)).

handler(Dispatch, Path) ->
    Req = #{host => <<"localhost">>, path => Path, method => <<"GET">>},
    {ok, _, #{handler := H}} = cowboy_router:execute(Req, #{dispatch => Dispatch}),
    H.

%% eAgent's default extensions in this tree (the sandbox's paths are in the
%% description), the Averato network kept to the Messenger, and Antodon's.
antodon_extensions() ->
    application:set_env(agents, extensions, [eagent_ext_market, eagent_ext_commerce, eagent_ext_files, eagent_ext_sandbox,
                                             eagent_ext_ncm, antodon_ext, antodon_messenger_ext]),
    ok = eagent_ext:load().

default_extensions() ->
    application:unset_env(agents, extensions),
    persistent_term:erase({eagent_ext, registry}).
