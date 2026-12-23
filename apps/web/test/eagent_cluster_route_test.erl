%%% eagent_cluster_route_test.erl — which requests go to another node of the
%%% cluster: two HTTP listeners here, "A" with the routing middleware and
%%% "B" standing for the other node (it says what reached it). Only the
%%% cluster's view of where instances live is given (eagent_cluster).
-module(eagent_cluster_route_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2]).

-define(A, cluster_route_a).
-define(B, cluster_route_b).

route_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [{N, F} || {N, F} <- [
        {"an ingest for a domain on B goes to B, body and all", fun ingest_remote/0},
        {"an ingest for a domain here stays here, and its handler gets the body", fun ingest_local/0},
        {"a search names its domain in its body too", fun search_remote/0},
        {"a domain in the path goes to its node", fun path_domain/0},
        {"the domains list is this node's to answer", fun domains_here/0},
        {"an instance's runs and monitor check go to its node", fun runs_and_check/0},
        {"a forwarded request is never forwarded again", fun once_only/0},
        {"an A2A request for an instance on B goes to B", fun a2a_forwarded/0}]] end}.

setup() ->
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    Any = cowboy_router:compile([{'_', [{"/[...]", ?MODULE, #{}}]}]),
    {ok, _} = cowboy:start_clear(?B, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => Any, side => <<"B">>}}),
    UrlB = <<"http://127.0.0.1:", (integer_to_binary(ranch:get_port(?B)))/binary>>,
    meck:new(eagent_cluster, [passthrough, no_link]),
    meck:expect(eagent_cluster, enabled, fun() -> true end),
    meck:expect(eagent_cluster, home, fun(<<"on-b">>) -> {remote, b@h, UrlB}; (_) -> none end),
    meck:expect(eagent_cluster, peer_nodes, fun() -> [] end),
    {ok, _} = cowboy:start_clear(?A, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => Any, side => <<"A">>},
                                   middlewares => [eagent_cluster_route, cowboy_router, cowboy_handler]}),
    ok.

cleanup(_) ->
    cowboy:stop_listener(?A), cowboy:stop_listener(?B),
    meck:unload(eagent_cluster).

%% Both sides: which side answered, and what reached it (the body through
%% eagent_cluster_route:read_body/1, as the knowledge handler reads it).
init(Req0, St) ->
    {ok, Body, Req} = eagent_cluster_route:read_body(Req0),
    Side = case cowboy_req:header(<<"x-eagent-forwarded">>, Req) of undefined -> <<"A">>; _ -> <<"B">> end,
    Out = #{side => Side, method => cowboy_req:method(Req), path => cowboy_req:path(Req), qs => cowboy_req:qs(Req),
            body => Body, a2a_version => cowboy_req:header(<<"a2a-version">>, Req, null),
            forwarded_host => cowboy_req:header(<<"x-forwarded-host">>, Req, null)},
    {ok, cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Out), Req), St}.

req(Method, Path) -> req(Method, Path, undefined, []).
req(Method, Path, Body, Hdrs) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?A)) ++ Path,
    R = case Body of
        undefined -> httpc:request(Method, {Url, Hdrs}, [], [{body_format, binary}]);
        _ -> httpc:request(Method, {Url, Hdrs, "application/json", Body}, [], [{body_format, binary}])
    end,
    {ok, {{_, 200, _}, H, B}} = R,
    {jsx:decode(B, [return_maps]), proplists:get_value("x-eagent-node", H)}.

ingest_remote() ->
    Body = jsx:encode(#{domain => <<"on-b">>, source => <<"a.md">>, text => binary:copy(<<"x">>, 200000)}),
    {#{<<"side">> := Side, <<"body">> := Got, <<"path">> := P}, Node} =
        req(post, "/api/knowledge/vector/ingest", Body, []),
    ?assertEqual({<<"B">>, "b@h", <<"/api/knowledge/vector/ingest">>}, {Side, Node, P}),
    ?assertEqual(Body, Got).

ingest_local() ->
    Body = jsx:encode(#{domain => <<"here-only">>, source => <<"a.md">>, text => <<"kept">>}),
    {#{<<"side">> := Side, <<"body">> := Got}, Node} = req(post, "/api/knowledge/vector/ingest", Body, []),
    ?assertEqual({<<"A">>, undefined}, {Side, Node}),
    ?assertEqual(Body, Got).

search_remote() ->
    {#{<<"side">> := <<"B">>}, "b@h"} =
        req(post, "/api/knowledge/vector/search", jsx:encode(#{domain => <<"on-b">>, query => <<"q">>}), []),
    {#{<<"side">> := <<"A">>}, undefined} =
        req(post, "/api/knowledge/vector/search", jsx:encode(#{domain => <<"elsewhere">>, query => <<"q">>}), []).

path_domain() ->
    {#{<<"side">> := <<"B">>, <<"path">> := <<"/api/knowledge/vector/on-b/sources">>}, "b@h"} =
        req(get, "/api/knowledge/vector/on-b/sources"),
    {#{<<"side">> := <<"A">>}, undefined} = req(get, "/api/knowledge/vector/other/sources").

domains_here() ->
    {#{<<"side">> := <<"A">>}, undefined} = req(get, "/api/knowledge/vector/domains").

runs_and_check() ->
    {#{<<"side">> := <<"B">>, <<"qs">> := <<"instance=on-b&limit=5">>}, "b@h"} = req(get, "/api/eagents/runs?instance=on-b&limit=5"),
    {#{<<"side">> := <<"A">>}, undefined} = req(get, "/api/eagents/runs?instance=here"),
    {#{<<"side">> := <<"B">>}, "b@h"} = req(post, "/api/eagents/monitor/on-b/check", <<"{}">>, []).

once_only() ->
    {#{<<"side">> := <<"B">>}, undefined} =
        req(get, "/api/knowledge/vector/on-b/sources", undefined, [{"x-eagent-forwarded", "c@h"}]).

a2a_forwarded() ->
    %% A2A's version header goes along (it was dropped: B answered 'version not
    %% supported'), and the address the client used
    {#{<<"side">> := <<"B">>, <<"path">> := <<"/a2a/on-b">>, <<"a2a_version">> := <<"1.0">>,
       <<"forwarded_host">> := FHost}, "b@h"} =
        req(post, "/a2a/on-b", jsx:encode(#{jsonrpc => <<"2.0">>, id => 1, method => <<"GetTask">>}), [{"a2a-version", "1.0"}]),
    ?assertEqual(<<"127.0.0.1:", (integer_to_binary(ranch:get_port(?A)))/binary>>, FHost),
    {#{<<"side">> := <<"A">>}, undefined} = req(post, "/a2a/here", <<"{}">>, []).
