%% learn_kstore.erl: the learning store, in this node
%%
%% Knowledge items, traces, eval cases and eval runs, in ETS:
%%   Knowledge items  persistent: their table is snapshotted right after every change, and
%%                    ranked by learn_kb_index in the node's vector store (vecstore), with a
%%                    keyword scan when that is not available
%%   Traces           a rolling window of the latest (MAX_TRACES); the long record of runs is
%%                    learn_archive's
%%   Eval cases, runs snapshotted every 60 s and at shutdown
%%
%% Persistence: with AGENTLEARN_DATA_DIR (or the learn `data_dir` setting) the tables are
%% snapshotted there and reloaded at start; unset = memory only, said at start.
%%
%% A knowledge write answers whether it is kept (the review of 20 December 2026: a write
%% that failed was reported as kept, and its promotion counted): ok once the snapshot is
%% written (or when the store is memory only, as configured), {error, {unsaved, Why}} when
%% it isn't. The item stays in memory, and the snapshot is tried again every minute until it
%% is written (status/1: unsaved_since). Searches rank only the items a filter admits (a
%% status, an instance), inside the ranking, so other instances' items never crowd them out.
%%
%% The mem0 backend was removed on 20 December 2026: unused, a Python service in an
%% otherwise local stack, and it lost writes silently. AGENTLEARN_KNOWLEDGE_BACKEND=mem0 is
%% logged as an error at start, and this store used.

-module(learn_kstore).
-behaviour(gen_server).

-include("learn.hrl").

%% Public API (mirrors learn_store.erl exactly)
-export([
    start_link/0,
    start_link/1,
    store_knowledge/2, get_item/2, update_item/2,
    list_all/2, list_pinned/2,
    query/4, hybrid_query/4,
    update_effectiveness/3, deprecate/3,
    store_trace/2, get_trace/2, get_traces/2,
    get_unanalyzed_traces/3, mark_trace_analyzed/2, mark_trace_analyzed/3, store_trace_if/3,
    store_eval_case/2, list_eval_cases/2, count_eval_cases/1,
    store_eval_run/2, get_eval_run/2,
    count_by_status/1, count_traces/1,
    query/5, status/1,
    %% Extended for episodic persistence shim
    raw_exec/3, raw_query/3,
    knowledge_backend/0       %% local
]).

-export([init/1, handle_call/3, handle_cast/2,
         handle_info/2, terminate/2, code_change/3]).

-define(MAX_TRACES,        2_000).  %% Rolling window of traces in ETS
-define(SNAPSHOT_MS,      60_000).  %% Trace/eval snapshot interval (when persisting)

%% ETS table names
-define(TAB_KNOWLEDGE, al_knowledge).   %% {item_id, #knowledge_item{}}
-define(TAB_TRACES,    al_traces).     %% {trace_id, #trace{}}
-define(TAB_EVAL,      al_eval).       %% {eval_id, #eval_case{}}
-define(TAB_EVAL_RUNS, al_eval_runs).  %% {run_id, #eval_run_report{}}

-record(state, {
    %% when knowledge last failed to be written, until a write succeeds
    unsaved_since = undefined :: undefined | integer()
}).

%% ---------------------------------------------------------------------------
%% Public API
%% ---------------------------------------------------------------------------

start_link()     -> start_link(#{}).
start_link(Opts) ->
    gen_server:start_link({local, learn_store}, ?MODULE, Opts, []).

store_knowledge(Pid, Item)             -> gen_server:call(Pid, {store_knowledge, Item}, 30_000).
get_item(Pid, Id)                      -> gen_server:call(Pid, {get_item, Id}).
update_item(Pid, Item)                 -> gen_server:call(Pid, {update_item, Item}, 30_000).
list_all(Pid, Status)                  -> gen_server:call(Pid, {list_all, Status}).
list_pinned(Pid, Status)               -> gen_server:call(Pid, {list_pinned, Status}).
query(Pid, Ctx, Status, Limit)         -> query(Pid, Ctx, Status, Limit, #{}).
%% Opts: instance => Id, only the items that instance may be offered (learn_kstore_injector)
query(Pid, Ctx, Status, Limit, Opts)   -> gen_server:call(Pid, {query, Ctx, Status, Limit, Opts}, 30_000).
%% #{backend, persistent, unsaved_since, items}
status(Pid)                            -> gen_server:call(Pid, status).
hybrid_query(Pid, Ctx, Status, Limit)  -> query(Pid, Ctx, Status, Limit, #{}).
update_effectiveness(Pid, Id, Helped)  -> gen_server:cast(Pid, {update_effectiveness, Id, Helped}).
deprecate(Pid, Id, Reason)             -> gen_server:call(Pid, {deprecate, Id, Reason}, 30_000).
store_trace(Pid, Trace)                -> gen_server:cast(Pid, {store_trace, Trace}).
get_trace(Pid, Id)                     -> gen_server:call(Pid, {get_trace, Id}).
get_traces(Pid, Limit)                 -> gen_server:call(Pid, {get_traces, Limit}).
get_unanalyzed_traces(Pid, Limit, PF)  -> gen_server:call(Pid, {get_unanalyzed, Limit, PF}).
mark_trace_analyzed(Pid, Id)           -> gen_server:cast(Pid, {mark_analyzed, Id}).
mark_trace_analyzed(Pid, Id, Seen)     -> gen_server:cast(Pid, {mark_analyzed, Id, Seen}).
store_trace_if(Pid, Trace, Seen)       -> gen_server:call(Pid, {store_trace_if, Trace, Seen}).
store_eval_case(Pid, Case)             -> gen_server:cast(Pid, {store_eval, Case}).
list_eval_cases(Pid, Tags)             -> gen_server:call(Pid, {list_eval, Tags}).
count_eval_cases(Pid)                  -> gen_server:call(Pid, count_eval).
store_eval_run(Pid, Report)            -> gen_server:cast(Pid, {store_eval_run, Report}).
get_eval_run(Pid, Id)                  -> gen_server:call(Pid, {get_eval_run, Id}).
count_by_status(Pid)                   -> gen_server:call(Pid, count_by_status).
count_traces(Pid)                      -> gen_server:call(Pid, count_traces).
raw_exec(_Pid, _Sql, _Params)          -> ok.       %% no-op (no SQL layer)
raw_query(_Pid, _Sql, _Params)         -> [].       %% no-op

%% ===========================================================================
%% gen_server callbacks
%% ===========================================================================

init(Opts) ->
    _ = Opts,
    process_flag(trap_exit, true),          %% so terminate/2 writes the snapshot
    Dir = ets_snapshot:usable_dir(data_dir()),
    Backend = knowledge_backend(),
    put(knowledge_backend, Backend),
    KnowledgeOpts = [named_table, set, public, {keypos, 1}, {read_concurrency, true}],
    ets_snapshot:restore(?TAB_KNOWLEDGE, Dir, fun() -> ets:new(?TAB_KNOWLEDGE, KnowledgeOpts) end),
    [ets_snapshot:restore(T, Dir, fun() -> ets:new(T, TOpts) end)
     || {T, TOpts} <- [{?TAB_TRACES,    [named_table, ordered_set, public, {keypos, 1}]},
                      {?TAB_EVAL,      [named_table, set, public, {keypos, 1}]},
                      {?TAB_EVAL_RUNS, [named_table, set, public, {keypos, 1}]}]],
    case Dir of
        undefined -> ok;
        _ ->
            logger:info("[kstore] persisting to ~s (~p trace(s) restored)",
                        [Dir, ets:info(?TAB_TRACES, size)]),
            erlang:send_after(?SNAPSHOT_MS, self(), snapshot)
    end,
    put(snapshot_dir, Dir),

    Count = ets:info(?TAB_KNOWLEDGE, size),
    logger:info("[kstore] knowledge: ~p item(s)~s", [Count,
                case Dir of undefined -> " (memory only: no AGENTLEARN_DATA_DIR)"; _ -> "" end]),
    %% the index may be older or empty (new vector store): rebuild it
    %% once the node's vector store is up, without blocking init
    spawn(fun() -> reindex_when_available(30) end),
    {ok, #state{}}.

%% ---------------------------------------------------------------------------
%% handle_call
%% ---------------------------------------------------------------------------

handle_call({store_knowledge, Item}, _From, State) ->
    kept(do_store(Item), State);

handle_call({get_item, Id}, _From, State) ->
    Reply = case ets:lookup(?TAB_KNOWLEDGE, Id) of
        [{_, Item}] -> Item;
        []          -> undefined
    end,
    {reply, Reply, State};

handle_call({update_item, Item}, _From, State) ->
    kept(do_store(Item), State);
handle_call(status, _From, #state{unsaved_since = U} = State) ->
    {reply, #{backend => local, persistent => get(snapshot_dir) =/= undefined, unsaved_since => U,
              items => ets:info(?TAB_KNOWLEDGE, size)}, State};

handle_call({list_all, Status}, _From, State) ->
    Items = all_items(),
    Filtered = filter_by_status(Items, Status),
    Sorted   = lists:sort(fun(A, B) ->
        A#knowledge_item.created_at >= B#knowledge_item.created_at
    end, Filtered),
    {reply, Sorted, State};

handle_call({list_pinned, Status}, _From, State) ->
    Items = [I || I <- all_items(),
                  I#knowledge_item.priority =:= pinned,
                  status_matches(I#knowledge_item.status, Status)],
    {reply, Items, State};

handle_call({query, Ctx, Status, Limit, Opts}, _From, State) ->
    Reply = do_search(Ctx, Status, Limit, Opts),
    {reply, Reply, State};

handle_call({deprecate, Id, _Reason}, _From, State) ->
    case ets:lookup(?TAB_KNOWLEDGE, Id) of
        [{_, Item}] ->
            Updated = Item#knowledge_item{status = deprecated},
            ets:insert(?TAB_KNOWLEDGE, {Id, Updated}),
            kept(save_knowledge(), State);
        [] ->
            {reply, {error, not_found}, State}
    end;

handle_call({get_trace, Id}, _From, State) ->
    Reply = case ets:lookup(?TAB_TRACES, Id) of
        [{_, Trace}] -> Trace;
        []           -> undefined
    end,
    {reply, Reply, State};

handle_call({get_traces, Limit}, _From, State) ->
    All   = [T || {_, T} <- ets:tab2list(?TAB_TRACES)],
    Sorted = lists:sort(fun(A, B) ->
        A#trace.created_at >= B#trace.created_at
    end, All),
    {reply, lists:sublist(Sorted, Limit), State};

handle_call({store_trace_if, #trace{trace_id = Id} = Trace, Seen}, _From, State) ->
    Current = case ets:lookup(?TAB_TRACES, Id) of [{_, #trace{outcome = O}}] -> O; [] -> undefined end,
    case Current =:= Seen of
        true ->
            ets:insert(?TAB_TRACES, {Id, Trace}),
            ok = learn_archive:add(Trace),
            evict_old_traces(),
            {reply, ok, State};
        false ->
            {reply, changed, State}
    end;
handle_call({get_unanalyzed, Limit, PrioritizeFailures}, _From, State) ->
    All = [T || {_, T} <- ets:tab2list(?TAB_TRACES),
                not T#trace.analyzed],
    Sorted = case PrioritizeFailures of
        true ->
            lists:sort(fun(A, B) ->
                ScoreA = case A#trace.outcome of
                    #outcome{status = failure} -> 0; _ -> 1 end,
                ScoreB = case B#trace.outcome of
                    #outcome{status = failure} -> 0; _ -> 1 end,
                if ScoreA =/= ScoreB -> ScoreA =< ScoreB;
                   true              -> A#trace.created_at =< B#trace.created_at
                end
            end, All);
        false ->
            lists:sort(fun(A, B) -> A#trace.created_at =< B#trace.created_at end, All)
    end,
    {reply, lists:sublist(Sorted, Limit), State};

handle_call({list_eval, Tags}, _From, State) ->
    Cases = [C || {_, C} <- ets:tab2list(?TAB_EVAL)],
    Filtered = case Tags of
        [] -> Cases;
        _  -> [C || C <- Cases,
                    lists:any(fun(T) -> lists:member(T, C#eval_case.tags) end, Tags)]
    end,
    {reply, Filtered, State};

handle_call(count_eval, _From, State) ->
    {reply, ets:info(?TAB_EVAL, size), State};

handle_call({get_eval_run, Id}, _From, State) ->
    Reply = case ets:lookup(?TAB_EVAL_RUNS, Id) of
        [{_, R}] -> R;
        []       -> undefined
    end,
    {reply, Reply, State};

handle_call(count_by_status, _From, State) ->
    Items  = all_items(),
    Counts = lists:foldl(fun(I, Acc) ->
        S = I#knowledge_item.status,
        maps:update_with(S, fun(N) -> N + 1 end, 1, Acc)
    end, #{}, Items),
    {reply, Counts, State};

handle_call(count_traces, _From, State) ->
    All    = [T || {_, T} <- ets:tab2list(?TAB_TRACES)],
    Total  = length(All),
    Success  = length([T || T <- All, T#trace.outcome =/= undefined,
                            T#trace.outcome#outcome.status =:= success]),
    Failure  = length([T || T <- All, T#trace.outcome =/= undefined,
                            T#trace.outcome#outcome.status =:= failure]),
    Partial  = length([T || T <- All, T#trace.outcome =/= undefined,
                            T#trace.outcome#outcome.status =:= partial]),
    Unanalyzed = length([T || T <- All, not T#trace.analyzed]),
    {reply, #{total => Total, success => Success, failure => Failure,
              partial => Partial, unanalyzed => Unanalyzed}, State};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown}, State}.

%% ---------------------------------------------------------------------------
%% handle_cast
%% ---------------------------------------------------------------------------

handle_cast({update_effectiveness, Id, Helped}, State) ->
    case ets:lookup(?TAB_KNOWLEDGE, Id) of
        [{_, Item}] ->
            TI   = Item#knowledge_item.times_injected + 1,
            TH   = Item#knowledge_item.times_helped + (if Helped -> 1; true -> 0 end),
            ER   = TH / TI,
            Updated = Item#knowledge_item{
                times_injected   = TI,
                times_helped     = TH,
                effectiveness_rate = ER,
                last_injected_at = erlang:system_time(millisecond)
            },
            %% counters: kept with the next snapshot (a minute at most)
            ets:insert(?TAB_KNOWLEDGE, {Id, Updated});
        [] -> ok
    end,
    {noreply, State};

handle_cast({store_trace, Trace}, State) ->
    ets:insert(?TAB_TRACES, {Trace#trace.trace_id, Trace}),
    %% the long record of runs (the window below keeps the latest only)
    ok = learn_archive:add(Trace),
    %% Rolling window — evict oldest if over limit
    evict_old_traces(),
    {noreply, State};

handle_cast({mark_analyzed, Id, Seen}, State) ->
    case ets:lookup(?TAB_TRACES, Id) of
        [{_, #trace{outcome = Seen} = Trace}] ->
            ets:insert(?TAB_TRACES, {Id, Trace#trace{analyzed = true}});
        _ -> ok                                   %% changed meanwhile, or gone
    end,
    {noreply, State};
handle_cast({mark_analyzed, Id}, State) ->
    case ets:lookup(?TAB_TRACES, Id) of
        [{_, Trace}] ->
            ets:insert(?TAB_TRACES, {Id, Trace#trace{analyzed = true}});
        [] -> ok
    end,
    {noreply, State};

handle_cast({store_eval, Case}, State) ->
    ets:insert(?TAB_EVAL, {Case#eval_case.eval_id, Case}),
    {noreply, State};

handle_cast({store_eval_run, Report}, State) ->
    ets:insert(?TAB_EVAL_RUNS, {Report#eval_run_report.run_id, Report}),
    {noreply, State};

handle_cast(_Msg, State) -> {noreply, State}.

%% ---------------------------------------------------------------------------
%% handle_info — periodic dirty sync
%% ---------------------------------------------------------------------------

handle_info(snapshot, State) ->
    %% the knowledge table is in the snapshot: a write that failed is tried again here
    State1 = case save_snapshot() of
                 ok -> saved(State);
                 {error, _} -> State
             end,
    erlang:send_after(?SNAPSHOT_MS, self(), snapshot),
    {noreply, State1};
handle_info(_Info, State) -> {noreply, State}.

terminate(_Reason, _State) ->
    _ = save_snapshot(),
    ok.

%% A knowledge write's answer: ok once it is kept; {error, {unsaved, Why}} when the snapshot
%% failed (the item stays in memory, and the snapshot is tried again every minute).
kept(ok, State) -> {reply, ok, saved(State)};
kept({error, Why}, #state{unsaved_since = U} = State) ->
    Since = case U of undefined -> erlang:system_time(millisecond); _ -> U end,
    {reply, {error, {unsaved, Why}}, State#state{unsaved_since = Since}}.

saved(#state{unsaved_since = undefined} = State) -> State;
saved(#state{unsaved_since = U} = State) ->
    logger:notice("[kstore] knowledge written again, unsaved since ~p ms ago",
                  [erlang:system_time(millisecond) - U]),
    State#state{unsaved_since = undefined}.

save_snapshot() ->
    case get(snapshot_dir) of
        undefined -> ok;
        Dir ->
            Tabs = [?TAB_TRACES, ?TAB_EVAL, ?TAB_EVAL_RUNS, ?TAB_KNOWLEDGE],
            case ets_snapshot:save(Tabs, Dir) of
                ok -> ok;
                {error, R} = E -> logger:warning("[kstore] snapshot to ~s failed: ~p", [Dir, R]), E
            end
    end.

data_dir() ->
    case os:getenv("AGENTLEARN_DATA_DIR") of
        D when is_list(D), D =/= "" -> D;
        _ -> application:get_env(learn, data_dir, undefined)
    end.

code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% ===========================================================================
%% Internal — knowledge storage
%% ===========================================================================

do_store(Item) ->
    Id = Item#knowledge_item.item_id,
    ets:insert(?TAB_KNOWLEDGE, {Id, Item}),
    case learn_kb_index:index(Item) of
        ok -> ok;
        {error, unavailable} -> ok;
        {error, R} -> logger:warning("[kstore] could not index ~s: ~p (keyword search only)", [Id, R])
    end,
    save_knowledge().

%% The Limit best items for Query that the filter admits: the status (undefined: any) and,
%% with Opts instance => Id, the items that instance may be offered. The filter is applied
%% inside the ranking (the vector store's, or the keyword scan), so that items left out never
%% take a place among the Limit.
do_search(Query, Status, Limit, Opts) ->
    StatusStr = case Status of
        undefined -> undefined;
        S when is_atom(S) -> atom_to_binary(S, utf8);
        S -> S
    end,
    %% instance => Id (undefined: a run of no instance): only what it may be offered; without
    %% the option, every instance's
    ForInstance = case maps:find(instance, Opts) of
                      {ok, Inst} -> fun(I) -> learn_kstore_injector:for_instance(I, Inst) end;
                      error -> fun(_) -> true end
                  end,
    Admits = fun(#knowledge_item{status = St} = I) ->
                 status_matches(St, StatusStr) andalso ForInstance(I)
             end,
    Filter = fun(_DocId, Meta) ->
                 case ets:lookup(?TAB_KNOWLEDGE, maps:get(<<"item_id">>, Meta, undefined)) of
                     [{_, Item}] -> Admits(Item);
                     [] -> false
                 end
             end,
    case learn_kb_index:search(Query, Limit, #{filter => Filter}) of
        {ok, Ids} ->
            [Item || Id <- lists:sublist(Ids, Limit), {_, Item} <- ets:lookup(?TAB_KNOWLEDGE, Id)];
        {error, _} ->
            %% Fallback: keyword search over the table, ranked by how many of the query's
            %% words (4+ letters) an item contains
            Words = [W || W <- re:split(string:lowercase(Query), <<"[^\\p{L}\\p{N}]+">>,
                                        [unicode, ucp, {return, binary}]),
                          string:length(W) >= 4],
            Scored = lists:filtermap(fun(I) ->
                Text = string:lowercase(<<(I#knowledge_item.content)/binary, " ",
                                          (I#knowledge_item.applies_when)/binary>>),
                case length([W || W <- lists:usort(Words), binary:match(Text, W) =/= nomatch]) of
                    0 -> false;
                    N -> {true, {N, I}}
                end
            end, [I || I <- all_items(), Admits(I)]),
            [I || {_, I} <- lists:sublist(lists:reverse(lists:keysort(1, Scored)), Limit)]
    end.

save_knowledge() ->
    case get(snapshot_dir) of
        undefined -> ok;
        Dir ->
            case ets_snapshot:save([?TAB_KNOWLEDGE], Dir) of
                ok -> ok;
                {error, R} = E -> logger:warning("[kstore] saving knowledge to ~s failed: ~p", [Dir, R]), E
            end
    end.

%% Always local; the mem0 backend was removed (20 December 2026): asking for it is an error,
%% said at start.
-spec knowledge_backend() -> local.
knowledge_backend() ->
    V = case os:getenv("AGENTLEARN_KNOWLEDGE_BACKEND") of
        E when is_list(E), E =/= "" -> E;
        _ -> application:get_env(learn, knowledge_backend, local)
    end,
    case string:lowercase(to_list(V)) of
        "local" -> ok;
        Other -> logger:error("[kstore] knowledge backend ~s is not available (mem0 was removed on 20 December "
                              "2026): the local store is used", [Other])
    end,
    local.

to_list(A) when is_atom(A) -> atom_to_list(A);
to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) -> L.

%% Wait (up to Tries x 2 s) for the node's vector store, then index every item.
reindex_when_available(0) ->
    logger:info("[kstore] no vector store in this node: knowledge search is by keyword");
reindex_when_available(Tries) ->
    case learn_kb_index:available() of
        true ->
            Items = [I || {_, I} <- ets:tab2list(?TAB_KNOWLEDGE)],
            N = learn_kb_index:reindex(Items),
            logger:info("[kstore] indexed ~p of ~p knowledge item(s) in the vector store",
                        [N, length(Items)]);
        false ->
            receive after 2000 -> ok end,
            reindex_when_available(Tries - 1)
    end.

%% ===========================================================================
%% ETS helpers
%% ===========================================================================

all_items() ->
    [Item || {_, Item} <- ets:tab2list(?TAB_KNOWLEDGE)].

filter_by_status(Items, undefined) -> Items;
filter_by_status(Items, Status) ->
    [I || I <- Items, status_matches(I#knowledge_item.status, Status)].

status_matches(_, undefined)       -> true;
status_matches(S, S)               -> true;
status_matches(S, B) when is_atom(S), is_binary(B) ->
    atom_to_binary(S, utf8) =:= B;
status_matches(_, _)               -> false.

evict_old_traces() ->
    case ets:info(?TAB_TRACES, size) of
        N when N > ?MAX_TRACES ->
            All    = lists:sort([{T#trace.created_at, Id}
                                 || {Id, T} <- ets:tab2list(?TAB_TRACES)]),
            Oldest = lists:sublist(All, N - ?MAX_TRACES),
            [ets:delete(?TAB_TRACES, Id) || {_, Id} <- Oldest];
        _ -> ok
    end.

