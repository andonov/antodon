%% eagent_cluster.erl — eagent on more than one node, deciding where work goes
%% by what each node has free.
%%
%% The nodes form an Erlang cluster (EAGENT_CLUSTER: the node names, e.g.
%% "eagent@10.0.0.1,eagent@10.0.0.2"; each node started with
%% EAGENT_NODE_NAME and the same cookie, run.sh). Without EAGENT_CLUSTER, or
%% on a node without distribution, everything stays local and nothing here
%% costs anything.
%%
%% Every ?TICK_MS each node connects to the others and asks each for its load
%% (local_load/0): model calls in flight against its model slots, jobs
%% running, the machine's load average per CPU, memory available, its
%% instances, its model, the URL its HTTP API is reached at.
%%
%% Two decisions use it:
%%   - a model call (complete/3, from agent_instance) goes to the node, among
%%     those serving the same model, with the most free model slots; it runs
%%     there with that node's own model server and credentials, and falls
%%     back to this node if the peer fails. The local node wins ties.
%%   - an instance lives on one node (its home: its profile, metrics,
%%     documents, procedures). A request for it on another node is forwarded
%%     to its home (eagent_cluster_route); a new instance is placed on the
%%     node with the most room (place/0), or the one asked for (?node=).
-module(eagent_cluster).
-behaviour(gen_server).

-export([start_link/0, enabled/0, nodes_load/0, local_load/0, home/1, place/0, place/1, peer_profiles/0, peer_nodes/0,
         on_peers/3, node_url/1,
         complete/3, local_complete/3, served_for_peer/3, note_instance/2, model_score/1, node_score/1, pick/2, pick/3, routable/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-include_lib("kernel/include/logger.hrl").

-define(TAB, eagent_cluster).
-define(TICK_MS, 5000).
-define(RPC_MS, 3000).
-define(STALE_MS, 20000).
-define(INFLIGHT, {?MODULE, inflight}).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% The cluster's node names (this node's included), from EAGENT_CLUSTER.
members() ->
    [list_to_atom(string:trim(N)) || N <- string:split(os:getenv("EAGENT_CLUSTER", ""), ",", all),
                                     string:trim(N) =/= ""].

enabled() -> node() =/= nonode@nohost andalso members() =/= [] andalso ets:info(?TAB) =/= undefined.

%% --- what this node has free ---

%% This node's load; fails (no report) while its instances can't be listed.
local_load() ->
    #{node => node(),
      url => list_to_binary(os:getenv("EAGENT_CLUSTER_URL", "http://127.0.0.1:" ++ os:getenv("AGENTS_PORT", "8080"))),
      model => list_to_binary(os:getenv("LLM_MODEL", "")),
      model_inflight => inflight(),
      %% model calls since start: run here (for this node or another), run for
      %% other nodes, sent to other nodes
      model_calls => counter(2), model_calls_for_peers => counter(3), model_calls_sent => counter(4),
      model_slots => env_int("EAGENT_MODEL_SLOTS", 4),
      jobs_running => jobs_running(),
      job_slots => env_int("EAGENT_JOB_SLOTS", 8),
      load1 => load1(),
      cpus => case erlang:system_info(logical_processors_available) of
                  unknown -> erlang:system_info(logical_processors);
                  C -> C
              end,
      mem_available_mb => mem_available_mb(),
      %% no report while the instances can't be listed (starting, stopping): a
      %% peer keeps the last one rather than hear "no instances"
      instances => [I || #{<<"id">> := I} <- device_profiles:list_profiles()],
      at => erlang:system_time(millisecond)}.

inflight() -> counter(1).

counter(I) ->
    case persistent_term:get(?INFLIGHT, undefined) of
        undefined -> 0;
        A -> atomics:get(A, I)
    end.

bump(I) ->
    case persistent_term:get(?INFLIGHT, undefined) of
        undefined -> ok;
        A -> atomics:add(A, I, 1)
    end.

jobs_running() ->
    case catch ets:select_count(eagent_jobs, [{{'_', #{status => running}}, [], [true]}]) of
        N when is_integer(N) -> N;
        _ -> 0
    end.

load1() ->
    case file:read_file("/proc/loadavg") of
        {ok, B} -> case catch binary_to_float(hd(binary:split(B, <<" ">>))) of F when is_float(F) -> F; _ -> 0.0 end;
        _ -> 0.0
    end.

mem_available_mb() ->
    case file:read_file("/proc/meminfo") of
        {ok, B} ->
            case re:run(B, "MemAvailable:\\s+(\\d+) kB", [{capture, all_but_first, binary}]) of
                {match, [K]} -> binary_to_integer(K) div 1024;
                _ -> null
            end;
        _ -> null
    end.

catch_list(F) -> case catch F() of L when is_list(L) -> L; _ -> [] end.

env_int(K, D) -> case catch list_to_integer(os:getenv(K, "")) of N when is_integer(N), N > 0 -> N; _ -> D end.

%% --- the nodes, as last heard ---

%% Every node heard from recently, this one first, each with up => true.
nodes_load() ->
    Now = erlang:system_time(millisecond),
    Local = case catch local_load() of
        #{node := _} = L -> L#{up => true};
        _ -> #{node => node(), url => <<>>, model => <<>>, model_inflight => 0, model_slots => 1, jobs_running => 0,
               job_slots => 1, load1 => 0.0, cpus => 1, mem_available_mb => null, instances => [], up => true,
               at => Now}
    end,
    Peers = case ets:info(?TAB) of
        undefined -> [];
        _ -> [L#{up => Now - At < ?STALE_MS, age_ms => Now - At} || {_, #{at := At} = L} <- ets:tab2list(?TAB)]
    end,
    [Local | lists:sort(fun(#{node := A}, #{node := B}) -> A =< B end, Peers)].

live_peers() -> [L || #{up := true, node := N} = L <- nodes_load(), N =/= node()].

%% Where an instance lives: local, {remote, Node, Url}, {down, Node} (its
%% node was last heard from with it, and is silent now) or none.
home(Id) ->
    case device_profiles:get_profile(Id) of
        {ok, _} -> local;
        _ -> remote_home(Id)
    end.

remote_home(Id) ->
    Peers = [L || #{node := N} = L <- nodes_load(), N =/= node()],
    case [L || #{instances := Is} = L <- Peers, lists:member(Id, Is)] of
        [#{node := N, url := U, up := true} | _] -> {remote, N, U};
        [#{node := N} | _] -> {down, N};
        [] -> none
    end.

%% A node's room for one more instance's work: lower is freer.
node_score(#{jobs_running := J, job_slots := JS, model_inflight := M, model_slots := MS, load1 := L} = X) ->
    Cpus = case maps:get(cpus, X, false) of C when is_integer(C), C > 0 -> C; _ -> 1 end,
    Mem = case maps:get(mem_available_mb, X, null) of N when is_integer(N), N < 2048 -> 10.0; _ -> 0.0 end,
    %% each instance monitors, learns and keeps data: a node's instances count, a little
    Insts = length(maps:get(instances, X, [])) / env_int("EAGENT_INSTANCE_SLOTS", 100),
    J / JS + M / MS + L / Cpus + Mem + Insts.

%% A node's model load: the share of its model slots in use.
model_score(#{model_inflight := M, model_slots := MS}) -> M / MS.

%% The best of Candidates by Score; this node wins unless another is better by
%% more than Margin. A model call crosses the network each time, so it needs
%% a clear gain (a quarter of the slots); placing an instance happens once.
pick(Score, Candidates) -> pick(Score, Candidates, 0.26).

pick(Score, Candidates, Margin) ->
    {Local, Others} = lists:partition(fun(#{node := N}) -> N =:= node() end, Candidates),
    case lists:sort(fun(A, B) -> Score(A) =< Score(B) end, Others) of
        [] -> local;
        [Best | _] ->
            case [L || L <- Local, Score(L) =< Score(Best) + Margin] of
                [_] -> local;
                [] -> {remote, maps:get(node, Best), maps:get(url, Best)}
            end
    end.

%% Where a new instance goes: local or {remote, Node, Url}.
place() ->
    case enabled() of
        true -> pick(fun node_score/1, [L || #{up := true} = L <- nodes_load()], 0.01);
        false -> local
    end.

%% Where a new instance goes when one node is asked for by name.
place(Want) when is_binary(Want) ->
    case [L || #{node := N, up := true} = L <- nodes_load(), atom_to_binary(N) =:= Want] of
        [#{node := N}] when N =:= node() -> local;
        [#{node := N, url := U}] -> {remote, N, U};
        [] -> {error, unknown_node}
    end.

%% An instance just created on Node through this node: known at once, not
%% only from Node's next report (a request right after would find nothing).
note_instance(Node, Id) ->
    case ets:info(?TAB) =/= undefined andalso ets:lookup(?TAB, Node) of
        [{_, #{instances := Is} = L}] -> ets:insert(?TAB, {Node, L#{instances := lists:usort([Id | Is])}}), ok;
        _ -> ok
    end.

%% The other nodes' instances, each with its node (the list of instances).
%% M:F(A) on every live peer: [{Node, Result}], the peers that answered in
%% time only ([] without a cluster). For lists the whole cluster shows.
-spec on_peers(module(), atom(), list()) -> [{node(), term()}].
on_peers(M, F, A) ->
    [{N, R} || N <- ?MODULE:peer_nodes(), {ok, R} <- [try {ok, erpc:call(N, M, F, A, ?RPC_MS)} catch _:_ -> error end]].

%% A node's HTTP address, as it announces it; undefined if unknown.
-spec node_url(node()) -> binary() | undefined.
node_url(Node) ->
    case [U || #{node := N, url := U} <- nodes_load(), N =:= Node] of
        [U | _] -> U;
        [] -> undefined
    end.

%% The other nodes heard from now ([] without a cluster).
-spec peer_nodes() -> [node()].
peer_nodes() ->
    case enabled() of
        false -> [];
        true -> [N || #{node := N} <- live_peers()]
    end.

peer_profiles() ->
    case enabled() of
        false -> [];
        true ->
            lists:append([[P#{<<"node">> => atom_to_binary(N)} || P <- Ps]
                          || #{node := N} <- live_peers(),
                             Ps <- [catch_list(fun() -> erpc:call(N, device_profiles, list_profiles, [], ?RPC_MS) end)]])
    end.

%% --- model calls ---

%% A model call from an instance: on the node with the most free model slots
%% among those serving Model. An instance's own endpoint (another than the
%% node's model server), or the fallback model, stay local. Sent to a peer
%% without this node's endpoint and key: the peer uses its own.
complete(Model, Messages, Opts) ->
    Local = fun() -> local_complete(Model, Messages, Opts) end,
    case enabled() andalso routable(Opts) of
        false -> Local();
        true ->
            M = to_bin(Model),
            Cands = [L || #{model := LM, up := true} = L <- nodes_load(), LM =:= M orelse LM =:= <<>>],
            case pick(fun model_score/1, Cands) of
                local -> Local();
                {remote, N, _} ->
                    T0 = erlang:monotonic_time(millisecond),
                    bump(4),
                    try erpc:call(N, ?MODULE, served_for_peer, [Model, Messages, maps:without([base_url, api_key], Opts)],
                                  call_timeout(Opts)) of
                        R ->
                            ?LOG_INFO("[CLUSTER] model call on ~s (~p ms)", [N, erlang:monotonic_time(millisecond) - T0]),
                            R
                    catch
                        Class:Why ->
                            ?LOG_WARNING("[CLUSTER] model call on ~s failed (~p:~0p); running it here", [N, Class, Why]),
                            Local()
                    end
            end
    end.

%% The node's default model server is shared; an instance's own is not.
routable(#{fallback_only := true}) -> false;
routable(#{base_url := U}) -> norm(U) =:= norm(os:getenv("VLLM_BASE_URL", ""));
routable(_) -> true.

norm(U) -> string:trim(to_bin(U), trailing, "/").

%% A model call another node sent here.
served_for_peer(Model, Messages, Opts) ->
    bump(3),
    local_complete(Model, Messages, Opts).

%% A model call on this node, counted while it runs.
local_complete(Model, Messages, Opts) ->
    A = persistent_term:get(?INFLIGHT, undefined),
    A =/= undefined andalso atomics:add(A, 1, 1),
    bump(2),
    try openai_chat:create_chat_completion(Model, Messages, Opts)
    after A =/= undefined andalso atomics:sub(A, 1, 1)
    end.

call_timeout(Opts) ->
    maps:get(timeout, Opts, 180000) + 10000.          %% openai_chat's own default, and a margin

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> list_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A);
to_bin(_) -> <<>>.

%% --- the gen_server: hears from the other nodes ---

init([]) ->
    %% 1 model calls in flight, 2 run here, 3 run for other nodes, 4 sent away
    persistent_term:put(?INFLIGHT, atomics:new(4, [{signed, true}])),
    ?TAB = ets:new(?TAB, [named_table, public, set, {read_concurrency, true}]),
    case node() =/= nonode@nohost andalso members() of
        false -> ok;
        [] -> ok;
        Ms ->
            ?LOG_NOTICE("[CLUSTER] ~s in a cluster of ~p", [node(), Ms]),
            ok = net_kernel:monitor_nodes(true),      %% a lost connection counts at once, not after ?STALE_MS
            self() ! tick
    end,
    {ok, #{}}.

handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info(tick, S) ->
    Self = self(),
    %% asked in parallel, so one node that hangs doesn't hold up the others
    [spawn(fun() -> hear(Self, N) end) || N <- members(), N =/= node()],
    erlang:send_after(?TICK_MS, self(), tick),
    {noreply, S};
handle_info({heard, N, L}, S) ->
    case ets:lookup(?TAB, N) of
        [{_, #{at := At}}] when At > 0 -> ok;
        _ -> ?LOG_NOTICE("[CLUSTER] ~s joined (~p instances, model ~s)", [N, length(maps:get(instances, L)), maps:get(model, L)])
    end,
    ets:insert(?TAB, {N, L}),
    {noreply, S};
handle_info({nodedown, N}, S) ->
    case ets:lookup(?TAB, N) of
        [{_, L}] ->
            ?LOG_WARNING("[CLUSTER] ~s is gone", [N]),
            ets:insert(?TAB, {N, L#{at := 0}});
        [] -> ok
    end,
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

hear(Parent, N) ->
    _ = net_kernel:connect_node(N),
    case catch erpc:call(N, ?MODULE, local_load, [], ?RPC_MS) of
        #{node := N} = L -> Parent ! {heard, N, L};
        _ -> ok
    end.
