%% learning_handler.erl
%%
%% GET  /api/learning   → agentlearn status for profile chats
%% POST /api/learning   → run a learn cycle now
%%
%% In a cluster each node learns from its own instances' runs, in its own
%% store: both answer for the whole cluster. The counts are summed, and
%% "nodes" has each node's own; a cycle runs on every node at once.
%% ?scope=node: this node only.
%% GET  /api/learning/report?window=7d|24h|30d&instance=
%%                       → does eagent learn on real traffic (eagent_learning_report)
%% GET  /api/learning/archive?instance=&outcome=&since=&until=&limit=
%%                       → this node's archived runs, newest first (learn_archive);
%%                         since/until in ms; with no parameter but ?stats=1, its size
%%
%% Only when agentlearn runs in this node (run.sh); 503 otherwise.
%% No compile-time dependency on learn: the runner returns plain maps.
-module(learning_handler).
-export([init/2]).
-export([merge/1]).   %% for tests

-define(STATUS_MS, 15_000).
-define(CYCLE_MS, 1_800_000).     %% a cycle validates candidates: minutes

init(Req0, archive) ->
    Req = case {cowboy_req:method(Req0), eagent_chat:learning()} of
        {<<"GET">>, true} ->
            Qs = cowboy_req:parse_qs(Req0),
            case proplists:get_value(<<"stats">>, Qs) of
                <<"1">> -> reply(200, learn_archive:stats(), Req0);
                _ ->
                    case archive_opts(Qs) of
                        {ok, Opts} ->
                            case learn_archive:list(Opts) of
                                {ok, Runs} -> reply(200, #{runs => Runs, count => length(Runs)}, Req0);
                                {error, no_archive} -> reply(404, #{error => <<"no archive on this node">>}, Req0)
                            end;
                        {error, Why} -> reply(400, #{error => Why}, Req0)
                    end
            end;
        {<<"GET">>, false} ->
            reply(503, #{error => <<"learn is not running in this node">>}, Req0);
        _ -> reply(405, #{error => <<"method not allowed">>}, Req0)
    end,
    {ok, Req, archive};
init(Req0, report) ->
    Req = case cowboy_req:method(Req0) of
        <<"GET">> ->
            Qs = cowboy_req:parse_qs(Req0),
            case window(proplists:get_value(<<"window">>, Qs, <<"7d">>)) of
                error -> reply(400, #{error => <<"window: 24h, 7d or 30d">>}, Req0);
                W ->
                    Inst = case proplists:get_value(<<"instance">>, Qs) of
                        I when is_binary(I), I =/= <<>> -> I;
                        _ -> all
                    end,
                    reply(200, eagent_learning_report:report(#{window_ms => W, instance => Inst}), Req0)
            end;
        _ -> reply(405, #{error => <<"method not allowed">>}, Req0)
    end,
    {ok, Req, report};
init(Req0, State) ->
    Req = case eagent_chat:learning() of
        true ->
            Local = proplists:get_value(<<"scope">>, cowboy_req:parse_qs(Req0)) =:= <<"node">>,
            case {cowboy_req:method(Req0), Local} of
                {<<"GET">>, true}   -> reply(200, learn_profile_runner:status_map(), Req0);
                {<<"POST">>, true}  -> reply(200, learn_profile_runner:learn_map(), Req0);
                {<<"GET">>, false}  -> reply(200, cluster(status_map, ?STATUS_MS), Req0);
                {<<"POST">>, false} -> reply(200, cluster(learn_map, ?CYCLE_MS), Req0);
                _                   -> reply(405, #{error => <<"method not allowed">>}, Req0)
            end;
        false ->
            reply(503, #{error => <<"learn is not running in this node">>,
                         hint => <<"start with run.sh">>}, Req0)
    end,
    {ok, Req, State}.

%% F on this node and, at the same time, on every other node learning: one map.
cluster(F, Timeout) ->
    Peers = eagent_cluster:peer_nodes(),
    Calls = [{N, erpc:send_request(N, fun() -> case eagent_chat:learning() of
                                                   true -> learn_profile_runner:F();
                                                   false -> not_learning
                                               end end)} || N <- Peers],
    Here = learn_profile_runner:F(),
    There = [{N, R} || {N, Ref} <- Calls,
                       R <- [try erpc:receive_response(Ref, Timeout) catch _:_ -> unreachable end],
                       is_map(R)],
    merge([{node(), Here} | There]).

%% Each node's map, and their counts summed (a cycle's duration: the longest;
%% the first node's for the rest).
-spec merge([{node(), map()}]) -> map().
merge([{_, First} | _] = PerNode) ->
    Sum = maps:map(fun(duration_ms, _) ->              %% the cycles run at the same time
                           lists:max([maps:get(duration_ms, M, 0) || {_, M} <- PerNode]);
                      (K, V) when is_integer(V) ->
                           lists:sum([maps:get(K, M, 0) || {_, M} <- PerNode, is_integer(maps:get(K, M, 0))]);
                      (_, V) -> V
                   end, First),
    case PerNode of
        [_] -> Sum;
        _ -> Sum#{nodes => maps:from_list([{atom_to_binary(N), M} || {N, M} <- PerNode])}
    end.

window(<<"24h">>) -> 86_400_000;
window(<<"7d">>) -> 7 * 86_400_000;
window(<<"30d">>) -> 30 * 86_400_000;
window(_) -> error.

reply(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req).

%% The archive's query: instance and outcome as given; since, until and limit integers.
archive_opts(Qs) ->
    try
        Opts = lists:foldl(fun({<<"instance">>, V}, A) when V =/= <<>> -> A#{instance => V};
                              ({<<"outcome">>, V}, A) when V =:= <<"success">>; V =:= <<"partial">>;
                                                          V =:= <<"failure">> -> A#{outcome => V};
                              ({<<"outcome">>, _}, _) -> throw(<<"outcome: success, partial or failure">>);
                              ({K, V}, A) when K =:= <<"since">>; K =:= <<"until">>; K =:= <<"limit">> ->
                                  A#{binary_to_atom(K) => binary_to_integer(V)};
                              (_, A) -> A
                           end, #{}, Qs),
        {ok, Opts}
    catch
        throw:Why -> {error, Why};
        error:badarg -> {error, <<"since, until and limit are integers (ms for since and until)">>}
    end.

