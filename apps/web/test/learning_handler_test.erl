%%% learning_handler_test.erl — in a cluster each node learns in its own
%%% store, so /api/learning answers for all of them: the counts summed, each
%%% node's own kept, and one node alone answered as it is.
-module(learning_handler_test).
-include_lib("eunit/include/eunit.hrl").

merge_test() ->
    A = #{knowledge_active => 150, traces_failure => 9, traces_total => 2000, avg_effectiveness => 0.5},
    B = #{knowledge_active => 3, traces_failure => 12, traces_total => 2000, avg_effectiveness => 0.9},
    M = learning_handler:merge([{'a@h', A}, {'b@h', B}]),
    ?assertMatch(#{knowledge_active := 153, traces_failure := 21, traces_total := 4000}, M),
    %% not a count: this node's
    ?assertEqual(0.5, maps:get(avg_effectiveness, M)),
    ?assertEqual(#{<<"a@h">> => A, <<"b@h">> => B}, maps:get(nodes, M)),
    %% one node: as it is
    ?assertEqual(A, learning_handler:merge([{'a@h', A}])).

%% a cycle's report: the counts of every node's cycle
cycle_test() ->
    A = #{traces_analyzed => 0, candidates_generated => 0, candidates_promoted => 0, duration_ms => 2},
    B = #{traces_analyzed => 6, candidates_generated => 6, candidates_promoted => 1, duration_ms => 90_000},
    ?assertMatch(#{traces_analyzed := 6, candidates_promoted := 1, duration_ms := 90_000}, learning_handler:merge([{'a@h', A}, {'b@h', B}])).

%% over HTTP, with this node standing in as a peer (erpc to itself): the
%% cluster's sum, a cycle on every node, and ?scope=node for this one alone
http_test_() ->
    {setup,
     fun() ->
         {ok, _} = application:ensure_all_started(inets),
         {ok, _} = application:ensure_all_started(cowboy),
         meck:new([eagent_chat, learn_profile_runner, eagent_cluster], [passthrough, no_link, non_strict]),
         meck:expect(eagent_chat, learning, fun() -> true end),
         meck:expect(learn_profile_runner, status_map, fun() -> #{knowledge_active => 2, traces_failure => 1} end),
         meck:expect(learn_profile_runner, learn_map, fun() -> #{candidates_promoted => 1, duration_ms => 5} end),
         meck:expect(eagent_cluster, peer_nodes, fun() -> [node()] end),
         {ok, _} = cowboy:start_clear(learning_handler_test, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
             #{env => #{dispatch => cowboy_router:compile([{'_', [{"/api/learning", learning_handler, []}]}])}}),
         ok
     end,
     fun(_) -> cowboy:stop_listener(learning_handler_test), meck:unload() end,
     fun(_) -> [?_test(begin
         ?assertMatch(#{<<"knowledge_active">> := 4, <<"traces_failure">> := 2}, get_json("/api/learning")),
         ?assertEqual(#{<<"knowledge_active">> => 2, <<"traces_failure">> => 1}, get_json("/api/learning?scope=node")),
         {ok, {{_, 200, _}, _, B}} = httpc:request(post, {url("/api/learning"), [], "application/json", <<>>}, [], [{body_format, binary}]),
         ?assertMatch(#{<<"candidates_promoted">> := 2, <<"duration_ms">> := 5}, jsx:decode(B, [return_maps])),
         ?assertEqual(2, meck:num_calls(learn_profile_runner, learn_map, []))
     end)] end}.

url(P) -> "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(learning_handler_test)) ++ P.
get_json(P) ->
    {ok, {{_, 200, _}, _, B}} = httpc:request(get, {url(P), []}, [], [{body_format, binary}]),
    jsx:decode(B, [return_maps]).
