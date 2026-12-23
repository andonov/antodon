%% eagent_owners.erl
%% Component owners work together. A profile names the instances it depends
%% on (`depends_on`) and others it may consult (`consults`); an instance's
%% related owners are those, plus the instances that depend on it. Its
%% agent gets the ask_owner tool and their names in its prompt
%% (device_profiles), and:
%%
%%   ask/3     one owner asks a related owner a question; the asked instance
%%             answers through its own pipeline (a learned procedure, or its
%%             model), as requester "owner:<asking id>". Only related owners
%%             can be asked (a model cannot query any instance, e.g. a
%%             person's); no cycles (A asks B while B is asking A) and at most
%%             ?MAX_DEPTH hops; the asked owner's approvals still apply to
%%             anything that would change its target.
%%   health/1  an instance's state from its monitoring: ok, abnormal (open
%%             alerts, abnormal checks), unknown
%%   context/1 its dependencies' health as text, for an alert's analysis
%%             (eagent_monitor)
%%   map/0     instances, their health and dependencies, for the dashboard
%%             (GET /api/eagents/map)
%%
%% In a cluster (eagent_cluster) the owners are those of every live node: a
%% profile may depend on or consult an instance on another node, and a
%% question for it runs on its node (answer/4 there, over Erlang
%% distribution), with the same chain of waiting owners, so cycles and depth
%% are judged across nodes too. Its health comes from its own node.
-module(eagent_owners).
-behaviour(gen_server).

-export([start_link/0, related/2, related_ids/2, ask/3, health/1, context/1, map/0, tool/1, chain/0]).
%% called on an instance's own node by another node of the cluster
-export([local_profiles/0, local_health/1, answer/4]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(MAX_DEPTH, 2).
-define(ASK_TIMEOUT_MS, 180_000).
-define(MAX_QUESTION, 4000).
-define(RPC_MS, 5000).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% -- Who is related -------------------------------------------------------------

%% P's related owners among Profiles (#{Id => Profile}): #{depends_on,
%% dependents, consults}, ids of existing instances only.
-spec related(map(), #{binary() => map()}) -> #{atom() => [binary()]}.
related(#{<<"id">> := Id} = P, Profiles) ->
    Exists = fun(X) -> X =/= Id andalso maps:is_key(X, Profiles) end,
    #{depends_on => [X || X <- maps:get(<<"depends_on">>, P, []), Exists(X)],
      consults => [X || X <- maps:get(<<"consults">>, P, []), Exists(X)],
      dependents => lists:sort([D || {D, Q} <- maps:to_list(Profiles), D =/= Id,
                                     lists:member(Id, maps:get(<<"depends_on">>, Q, []))])}.

-spec related_ids(map(), #{binary() => map()}) -> [binary()].
related_ids(P, Profiles) ->
    #{depends_on := A, consults := B, dependents := C} = related(P, Profiles),
    lists:usort(A ++ B ++ C).

%% -- Asking --------------------------------------------------------------------

%% From asks To. {ok, #{owner, answer, path, health}} | {error, Why}.
-spec ask(binary(), binary(), binary()) -> {ok, map()} | {error, term()}.
ask(From, To, Question) when is_binary(Question), byte_size(Question) > 0,
                             byte_size(Question) =< ?MAX_QUESTION ->
    Profiles = profiles_around(From),
    case {maps:find(From, Profiles), maps:find(To, Profiles)} of
        {error, _} -> {error, {unknown_instance, From}};
        %% not among From's related owners: one that exists is not related
        {_, error} ->
            case where(To) of
                none -> {error, {unknown_owner, To}};
                _ -> {error, {not_related, To}}
            end;
        {{ok, FP}, {ok, TP}} ->
            case lists:member(To, related_ids(FP, Profiles)) of
                false -> {error, {not_related, To}};
                true ->
                    R = guarded(From, To, fun(Chain) -> run(From, TP, Question, Chain) end),
                    eagent_events:emit(<<"owner.asked">>, To, #{from => From, question => Question,
                                                                 answer => case R of {ok, A} -> A; Other -> Other end}),
                    R
            end
    end;
ask(_, _, _) ->
    {error, {bad_question, <<"a question of 1 to 4000 bytes">>}}.

%% Cycles and depth are judged on this request's own chain of questions:
%% the instances waiting, directly or not, on From's answer (chain/0, carried
%% with the question to the asked owner's agent and its tool calls), never on
%% other requests' questions that happen to be open at the same time.
guarded(From, To, Fun) ->
    Waiting = chain(),
    if
        To =:= From -> {error, cannot_ask_itself};
        true ->
            case lists:member(To, Waiting) of
                true -> {error, {cycle, To}};            %% To is waiting on From already
                false when length(Waiting) >= ?MAX_DEPTH -> {error, {too_deep, ?MAX_DEPTH}};
                false -> Fun([From | Waiting])
            end
    end.

%% The instances waiting on this one's answer, nearest first ([] for a
%% request from a person or a service).
-spec chain() -> [binary()].
chain() ->
    case get(eagent_ask_chain) of
        L when is_list(L) -> L;
        _ -> []
    end.

run(From, #{<<"id">> := To} = TP, Question, Chain) ->
    Timeout = ?ASK_TIMEOUT_MS div length(Chain),
    case where(To) of
        local -> run(From, TP, Question, Chain, Timeout, fun() -> answer(From, To, Question, Chain) end);
        {remote, Node, _} ->
            run(From, TP, Question, Chain, Timeout,
                fun() -> try erpc:call(Node, ?MODULE, answer, [From, To, Question, Chain], Timeout)
                         catch C:R -> {C, {owner_node, Node, R}} end end);
        {down, Node} -> {error, {owner_unreachable, To, Node}};
        none -> {error, {unknown_owner, To}}
    end.

%% The asked owner's answer, run on its own node: its pipeline, as requester
%% "owner:<From>", with Chain (who waits on it) for its own questions.
-spec answer(binary(), binary(), binary(), [binary()]) -> term().
answer(From, To, Question, Chain) ->
    put(eagent_ask_chain, Chain),
    Q = <<"[A question from the owner of ", From/binary, " (another eagent instance). "
          "Answer it from your component's point of view, briefly.]\n\n", Question/binary>>,
    catch eagent_chat:chat(To, Q, #{requester => <<"owner:", From/binary>>}).

run(_From, #{<<"id">> := To, <<"name">> := Name}, _Question, _Chain, Timeout, Answer) ->
    Self = self(),
    {Pid, MRef} = spawn_monitor(fun() -> Self ! {self(), Answer()} end),
    receive
        {Pid, {ok, #{reply := Reply} = R}} ->
            erlang:demonitor(MRef, [flush]),
            Base = #{owner => To, name => Name, answer => Reply, path => maps:get(path, R, null),
                     health => health(To)},
            {ok, case maps:get(quality, R, null) of
                     #{unfounded_value := true} ->
                         %% it states its target's values without having read them now
                         Base#{unverified => <<"This answer states values of ", To/binary, " without reading its "
                                               "data for this question: treat them as unverified; ask again for "
                                               "values read now if they matter.">>};
                     _ -> Base
                 end};
        {Pid, Other} ->
            erlang:demonitor(MRef, [flush]),
            {error, {owner_failed, To, Other}};
        {'DOWN', MRef, process, Pid, Why} ->
            {error, {owner_failed, To, Why}}
    %% a question asked further down a chain gets less time, so it ends
    %% before the one waiting on it (180 s, then 90 s)
    after Timeout ->
        exit(Pid, kill),
        erlang:demonitor(MRef, [flush]),
        {error, {owner_timeout, To}}
    end.

%% The instances' ask_owner tool (agent_tools): {"owner": id, "question"},
%% asked by the instance whose agent runs it.
-spec tool(map()) -> {ok, map()} | {error, term()}.
tool(#{<<"owner">> := To, <<"question">> := Q}) when is_binary(To), is_binary(Q) ->
    case get(eagent_agent_id) of
        <<"profile-", From/binary>> ->
            case ask(From, To, Q) of
                {ok, R} ->
                    Out = #{<<"owner">> => To, <<"answer">> => maps:get(answer, R),
                            <<"owner_health">> => maps:get(state, maps:get(health, R))},
                    {ok, case R of
                             #{unverified := U} -> Out#{<<"unverified">> => U};
                             _ -> Out
                         end};
                {error, Why} ->
                    {error, iolist_to_binary([io_lib:format("could not ask ~s: ~0p", [To, Why]),
                                              case Why of
                                                  {E, _} when E =:= not_related; E =:= unknown_owner ->
                                                      [". You can ask: ", whom_to_ask(From)];
                                                  {owner_timeout, _} ->
                                                      ". It did not answer in time: say so, and try once more only if it matters";
                                                  _ -> []
                                              end])}
            end;
        _ ->
            {error, <<"ask_owner is only for eagent instances">>}
    end;
tool(_) ->
    {error, <<"ask_owner needs {\"owner\": instance id, \"question\": text}">>}.

%% The instances From may ask, with what each is.
whom_to_ask(From) ->
    Profiles = profiles_around(From),
    case maps:find(From, Profiles) of
        {ok, FP} ->
            case related_ids(FP, Profiles) of
                [] -> <<"none (no dependencies or consulted instances in your profile)">>;
                Ids -> lists:join(", ", [[I, " (", maps:get(<<"name">>, maps:get(I, Profiles), I), ")"] || I <- Ids])
            end;
        error -> <<"none">>
    end.

%% -- Health and context ------------------------------------------------------------

%% #{state => ok | abnormal | unknown, abnormal => [what], open_alerts => N}.
-spec health(binary()) -> map().
health(Id) ->
    case where(Id) of
        {remote, Node, _} ->
            try erpc:call(Node, ?MODULE, local_health, [Id], ?RPC_MS)
            catch _:_ -> #{state => unknown, abnormal => [], open_alerts => 0}
            end;
        _ -> local_health(Id)
    end.

%% An instance's health from this node's monitoring.
-spec local_health(binary()) -> map().
local_health(Id) ->
    Alerts = catch_list(fun() -> eagent_monitor:alerts(#{instance => Id}) end),
    Results = case catch eagent_monitor:status(Id) of
        #{Id := #{results := Rs}} -> Rs;
        _ -> []
    end,
    Abnormal = lists:usort([what(R) || R <- Results, maps:get(state, R, null) =:= abnormal] ++
                           [maps:get(key, A, <<"alert">>) || A <- Alerts]),
    State = if
        Abnormal =/= [] -> abnormal;
        Results =:= [] -> unknown;
        true ->
            case lists:any(fun(R) -> maps:get(state, R, null) =:= ok end, Results) of
                true -> ok;
                false -> unknown
            end
    end,
    #{state => State, abnormal => Abnormal, open_alerts => length(Alerts)}.

%% The dependencies' health, as lines for an analysis request; <<>> without any.
-spec context(map()) -> binary().
context(#{<<"id">> := Id} = P) ->
    Profiles = profiles_around(Id),
    case maps:get(depends_on, related(P, Profiles)) of
        [] -> <<>>;
        Deps ->
            Lines = [begin
                         #{state := St, abnormal := Ab} = health(D),
                         Name = maps:get(<<"name">>, maps:get(D, Profiles)),
                         [<<"\n- ">>, D, <<" (">>, Name, <<"): ">>, atom_to_binary(St),
                          case Ab of [] -> <<>>; _ -> [<<", ">>, lists:join(<<"; ">>, Ab)] end]
                     end || D <- Deps],
            iolist_to_binary([<<"\n\nThis component depends on (current state from their monitoring):">>, Lines,
                              <<"\nIf one of them is abnormal it may be the cause; you can ask its owner with ask_owner.">>])
    end.

%% For the dashboard: every instance with its health and owner, and the
%% depends_on / consults edges between existing instances.
-spec map() -> map().
map() ->
    Profiles = all_profiles(),
    Nodes = [#{id => Id, name => maps:get(<<"name">>, P), kind => maps:get(<<"kind">>, P),
               owner => case maps:get(<<"owner">>, P, null) of #{<<"name">> := N} -> N; _ -> null end,
               health => health(Id)}
             || {Id, P} <- lists:keysort(1, maps:to_list(Profiles))],
    Edges = lists:append([[#{from => Id, to => D, kind => K} || D <- maps:get(Kb, P, []), maps:is_key(D, Profiles), D =/= Id]
                          || {Id, P} <- maps:to_list(Profiles),
                             {K, Kb} <- [{depends_on, <<"depends_on">>}, {consults, <<"consults">>}]]),
    #{nodes => Nodes, edges => Edges}.

%% -- gen_server ----------------------------------------------------------------------

init([]) ->
    {ok, #{}}.

handle_call(_Req, _From, S) -> {reply, {error, unknown_request}, S}.
handle_cast(_Msg, S) -> {noreply, S}.
handle_info(_Info, S) -> {noreply, S}.
terminate(_Reason, _S) -> ok.
code_change(_OldVsn, S, _Extra) -> {ok, S}.

%% -- Internal -----------------------------------------------------------------------

%% What one question needs: the instance and its related owners. On a single
%% node, from device_profiles' dependents index (relations_of/1); in a cluster,
%% every live node's owners, since related ones may live elsewhere.
profiles_around(Id) ->
    case catch_list(fun eagent_cluster:peer_nodes/0) of
        [] -> device_profiles:relations_of(Id);
        _ -> all_profiles()
    end.

%% Every owner: this node's, and in a cluster every live node's (this
%% node's win on the same id).
all_profiles() ->
    Peers = [try erpc:call(N, ?MODULE, local_profiles, [], ?RPC_MS) catch _:_ -> #{} end
             || N <- catch_list(fun eagent_cluster:peer_nodes/0)],
    lists:foldl(fun(Ps, Acc) when is_map(Ps) -> maps:merge(Ps, Acc); (_, Acc) -> Acc end, local_profiles(), Peers).

%% This node's owners: #{Id => Profile}.
-spec local_profiles() -> #{binary() => map()}.
local_profiles() ->
    maps:from_list([{Id, P} || #{<<"id">> := Id} <- catch_list(fun device_profiles:list_profiles/0),
                               {ok, P} <- [catch device_profiles:get_profile(Id)]]).

%% Where an owner lives: local, {remote, Node, Url}, {down, Node} or none.
where(Id) ->
    case catch device_profiles:get_profile(Id) of
        {ok, _} -> local;
        _ -> try eagent_cluster:home(Id) catch _:_ -> none end
    end.

what(#{kind := metric, metric := M} = R) ->
    iolist_to_binary([M, <<" = ">>, io_lib:format("~p", [maps:get(value, R, null)]),
                      case maps:get(unit, R, null) of null -> <<>>; U -> [<<" ">>, U] end]);
what(#{kind := check, check := C}) -> <<"check failed: ", C/binary>>;
what(R) -> maps:get(key, R, <<"?">>).

catch_list(F) -> try F() of L when is_list(L) -> L; _ -> [] catch _:_ -> [] end.
