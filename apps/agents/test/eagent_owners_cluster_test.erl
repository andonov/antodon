%%% eagent_owners_cluster_test.erl — owners on two nodes of a cluster: a real
%%% second Erlang node (OTP's peer), an owner on each, and questions asked
%%% across them over Erlang distribution. Only the cluster's view of its
%%% nodes is given (eagent_cluster's peer_nodes/0 and home/1); everything
%%% else runs for real on both nodes: the profiles, who may ask whom, the
%%% question run on the asked owner's node, cycles across nodes, health.
%%%
%%% Needs distribution (epmd); skipped when this VM cannot be made a node.
-module(eagent_owners_cluster_test).
-include_lib("eunit/include/eunit.hrl").

-export([start_side/1]).

cluster_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(skip) -> [];
        (Ctx) -> [{N, fun() -> F(Ctx) end} || {N, F} <- [
            {"an owner on A sees B's owners", fun sees_both/1},
            {"its prompt names the owner on B, whom it may ask", fun prompt_names_remote/1},
            {"A asks an owner on B; it answers on B", fun asks_across/1},
            {"and B asks back on A", fun asks_back/1},
            {"only related owners, across nodes too", fun related_only/1},
            {"no cycle across the two nodes", fun no_cycle/1},
            {"a remote owner's health comes from its node", fun remote_health/1},
            {"an owner on a silent node is unreachable, not unknown", fun down_node/1}]]
     end}.

setup() ->
    case start_dist() of
        false -> skip;
        true ->
            Root = filename:join(element(2, file:get_cwd()),
                                 "_build/test/owners_cluster_" ++ integer_to_list(erlang:unique_integer([positive]))),
            {ok, Peer, B} = peer:start(#{name => peer:random_name(owners_b), host => "127.0.0.1", longnames => true,
                                         args => lists:append([["-pa", D] || D <- code:get_path()])}),
            ok = start_side(filename:join(Root, "a")),
            ok = erpc:call(B, ?MODULE, start_side, [filename:join(Root, "b")]),
            %% the owners: the pump on A depends on the valve on B; the valve
            %% consults the pump; a person on B no owner may ask
            Put = fun(Node, Id, Extra) ->
                      {ok, _} = erpc:call(Node, device_profiles, put_profile,
                                          [Extra#{<<"id">> => Id, <<"name">> => <<"Unit ", Id/binary>>,
                                                  <<"kind">> => <<"component">>}])
                  end,
            Put(node(), <<"pump">>, #{<<"depends_on">> => [<<"valve">>]}),
            Put(B, <<"valve">>, #{<<"consults">> => [<<"pump">>]}),
            Put(B, <<"hr">>, #{<<"kind">> => <<"person">>}),
            %% each node knows the other
            view(node(), B, [<<"valve">>, <<"hr">>]),
            view(B, node(), [<<"pump">>]),
            #{peer => Peer, b => B, root => Root}
    end.

cleanup(skip) -> ok;
cleanup(#{peer := Peer, root := Root}) ->
    catch peer:stop(Peer),
    meck:unload(),
    [catch gen_server:stop(M) || M <- [eagent_owners, device_profiles, agent_tools]],
    file:del_dir_r(Root).

start_dist() ->
    case node() of
        nonode@nohost ->
            _ = os:cmd("epmd -daemon"),
            case net_kernel:start(list_to_atom("owners_a_" ++ integer_to_list(erlang:unique_integer([positive])) ++ "@127.0.0.1"),
                                  #{name_domain => longnames}) of
                {ok, _} -> true;
                _ -> false
            end;
        _ -> true
    end.

%% One side: its own profiles, its owners, and an eagent_chat whose answer
%% says which node gave it; "ask <id>" makes the asked owner ask that one.
start_side(Dir) ->
    [os:putenv(V, filename:join(Dir, S)) || {V, S} <- [{"AGENTS_PROFILES_DIR", "profiles"},
                                                      {"AGENTS_PROCEDURES_DIR", "procedures"},
                                                      {"AGENTS_STATS_DIR", "stats"}]],
    [catch gen_server:stop(M) || M <- [eagent_owners, device_profiles, agent_tools], whereis(M) =/= undefined],
    [begin {ok, P} = M:start_link(), unlink(P) end || M <- [device_profiles, eagent_owners]],
    {ok, T} = agent_tools:start_link(#{}), unlink(T),
    ok = meck:new(eagent_chat, [passthrough, no_link]),
    ok = meck:expect(eagent_chat, chat,
        fun(To, Q, #{requester := <<"owner:", _/binary>>}) ->
                case lists:last(binary:split(Q, <<"\n\n">>, [global])) of
                    <<"ask ", Next/binary>> ->
                        {ok, #{reply => iolist_to_binary(io_lib:format("~p", [eagent_owners:ask(To, Next, <<"and you?">>)])),
                               path => deep}};
                    _ ->
                        {ok, #{reply => <<To/binary, " is fine, from ", (atom_to_binary(node()))/binary>>, path => fast}}
                end
        end),
    ok.

%% What eagent_cluster would know on Node: the other node is up and holds Ids.
view(Node, Other, Ids) ->
    ok = erpc:call(Node, meck, new, [eagent_cluster, [passthrough, no_link]]),
    ok = erpc:call(Node, meck, expect, [eagent_cluster, peer_nodes, fun() -> [Other] end]),
    ok = erpc:call(Node, meck, expect, [eagent_cluster, home,
        fun(Id) -> case lists:member(Id, Ids) of true -> {remote, Other, <<"http://other">>}; false -> none end end]).

sees_both(_) ->
    ?assertEqual([<<"valve">>], eagent_owners:related_ids(maps:get(<<"pump">>, local()), all())),
    #{nodes := Ns, edges := Es} = eagent_owners:map(),
    ?assertEqual([<<"hr">>, <<"pump">>, <<"valve">>], lists:sort([maps:get(id, N) || N <- Ns])),
    ?assert(lists:member(#{from => <<"pump">>, to => <<"valve">>, kind => depends_on}, Es)).

asks_across(#{b := B}) ->
    {ok, #{owner := <<"valve">>, answer := A, path := fast}} =
        eagent_owners:ask(<<"pump">>, <<"valve">>, <<"is your flow normal?">>),
    ?assertEqual(<<"valve is fine, from ", (atom_to_binary(B))/binary>>, A).

asks_back(#{b := B}) ->
    {ok, #{answer := A}} = erpc:call(B, eagent_owners, ask, [<<"valve">>, <<"pump">>, <<"your load?">>]),
    ?assertEqual(<<"pump is fine, from ", (atom_to_binary(node()))/binary>>, A).

related_only(_) ->
    ?assertEqual({error, {not_related, <<"hr">>}}, eagent_owners:ask(<<"pump">>, <<"hr">>, <<"salaries?">>)),
    ?assertEqual({error, {unknown_owner, <<"nobody">>}}, eagent_owners:ask(<<"pump">>, <<"nobody">>, <<"x">>)).

%% pump (A) asks valve (B), and valve asks pump back while pump waits
no_cycle(_) ->
    {ok, #{answer := A}} = eagent_owners:ask(<<"pump">>, <<"valve">>, <<"ask pump">>),
    ?assertEqual(<<"{error,{cycle,<<\"pump\">>}}">>, A).

remote_health(#{b := B}) ->
    ok = erpc:call(B, meck, new, [eagent_monitor, [passthrough, no_link]]),
    ok = erpc:call(B, meck, expect, [eagent_monitor, alerts, fun(#{instance := <<"valve">>}) -> [#{key => <<"flow_low">>}];
                                                               (_) -> [] end]),
    ok = erpc:call(B, meck, expect, [eagent_monitor, status, fun(_) -> #{} end]),
    try
        ?assertMatch(#{state := abnormal, abnormal := [<<"flow_low">>], open_alerts := 1}, eagent_owners:health(<<"valve">>))
    after
        erpc:call(B, meck, unload, [eagent_monitor])
    end.

down_node(#{b := B}) ->
    meck:expect(eagent_cluster, home, fun(<<"valve">>) -> {down, B}; (_) -> none end),
    try
        ?assertEqual({error, {owner_unreachable, <<"valve">>, B}}, eagent_owners:ask(<<"pump">>, <<"valve">>, <<"x">>))
    after
        meck:expect(eagent_cluster, home, fun(<<"valve">>) -> {remote, B, <<"http://other">>}; (<<"hr">>) -> {remote, B, <<"http://other">>}; (_) -> none end)
    end.

local() -> eagent_owners:local_profiles().
all() -> maps:merge(erpc:call(node(), eagent_owners, local_profiles, []),
                    erpc:call(hd(eagent_cluster:peer_nodes()), eagent_owners, local_profiles, [])).

prompt_names_remote(_) ->
    P = device_profiles:prompt(<<"pump">>),
    ?assert(is_binary(P)),
    ?assertNotEqual(nomatch, binary:match(P, <<"valve">>)),
    ?assertNotEqual(nomatch, binary:match(P, <<"ask_owner">>)).
