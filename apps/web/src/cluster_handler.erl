%% cluster_handler.erl — GET /api/v1/cluster: the eagent nodes, what each has
%% free, and where the next new instance would go (eagent_cluster). Operator
%% level: client tokens never reach it (nova_auth).
-module(cluster_handler).
-export([init/2]).

init(Req0, State) ->
    Nodes = [maps:without([instances], L#{instances_count => length(maps:get(instances, L, [])),
                                         score => eagent_cluster:node_score(L)})
             || L <- eagent_cluster:nodes_load()],
    Next = case eagent_cluster:place() of local -> node(); {remote, N, _} -> N end,
    Body = #{node => node(), clustered => eagent_cluster:enabled(), nodes => Nodes, next_instance_on => Next},
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>, <<"cache-control">> => <<"no-store">>},
                           jsx:encode(Body), Req0),
    {ok, Req, State}.
