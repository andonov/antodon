%% procedure_store.erl
%% The procedures an eagent instance (a device profile) has learned, kept
%% local: one ETS table snapshotted to AGENTS_PROCEDURES_DIR (else the agents
%% `procedures_dir` setting, default /data/procedures), and each procedure's
%% example request indexed in that instance's own vector_knowledge_store
%% domain ("proc-" + a hash of the instance id), so a request can be matched
%% to a procedure without a model.
%%
%% A procedure (map, binary keys so it encodes as JSON as it is):
%%   id, instance, example (the request it was learned from), norm (its
%%   normalised form, for exact matches), kind (<<"steps">> | <<"answer">>),
%%   steps [#{tool, args}], answer (kind answer), status (<<"candidate">> |
%%   <<"active">> | <<"retired">>), reason, source_traces, fast_traces,
%%   uses, created_at, updated_at, last_used_at.
%% fast_path decides what goes in; this module only stores and finds.
-module(procedure_store).
-behaviour(gen_server).
-compile({no_auto_import, [get/1]}).

-export([start_link/0,
         put_procedure/1, get/1, list/1, delete/1, update/2,
         find_exact/2, find_similar/3, domain/1, dir/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TAB, eagent_procedures).     %% {Id, Instance, Norm, Procedure}
-define(SAVE_DELAY_MS, 5_000).

%% -- API ----------------------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Store (insert or replace) a procedure and index its example. Indexing
%% needs the embeddings endpoint; without it the procedure is still found
%% by exact match.
-spec put_procedure(map()) -> ok.
put_procedure(#{<<"id">> := Id, <<"instance">> := Inst, <<"example">> := Example} = P) ->
    ok = gen_server:call(?MODULE, {put, P}),
    case catch vector_knowledge_store:index_document(domain(Inst), Id, Example,
                                                     #{<<"instance">> => Inst}) of
        ok -> ok;
        Err -> logger:info("[procedures] ~s not indexed for similarity (~0p): exact match only",
                           [Id, Err])
    end,
    ok.

-spec get(binary()) -> {ok, map()} | not_found.
get(Id) ->
    case ets:lookup(?TAB, Id) of
        [{_, _, _, P}] -> {ok, P};
        []             -> not_found
    end.

-spec list(binary()) -> [map()].
list(Inst) ->
    lists:sort(fun(A, B) -> maps:get(<<"created_at">>, A) =< maps:get(<<"created_at">>, B) end,
               [P || {_, _, _, P} <- ets:match_object(?TAB, {'_', Inst, '_', '_'})]).

-spec delete(binary()) -> ok.
delete(Id) ->
    case get(Id) of
        {ok, #{<<"instance">> := Inst}} ->
            catch vector_knowledge_store:delete_document(domain(Inst), Id),
            gen_server:call(?MODULE, {delete, Id});
        not_found ->
            ok
    end.

%% Apply Fun to the stored procedure atomically; Fun returns the new map.
-spec update(binary(), fun((map()) -> map())) -> {ok, map()} | not_found.
update(Id, Fun) ->
    gen_server:call(?MODULE, {update, Id, Fun}).

-spec find_exact(binary(), binary()) -> [map()].
find_exact(Inst, Norm) ->
    [P || {_, _, _, P} <- ets:match_object(?TAB, {'_', Inst, Norm, '_'})].

%% Procedures of Inst whose example is at least MinScore similar to Text,
%% best first, as [{Score, Procedure}]. [] when the instance has none or
%% embeddings are unavailable.
-spec find_similar(binary(), binary(), float()) -> [{float(), map()}].
find_similar(Inst, Text, MinScore) ->
    case ets:match_object(?TAB, {'_', Inst, '_', '_'}, 1) of
        '$end_of_table' -> [];
        _ ->
            case catch vector_knowledge_store:search(domain(Inst), Text, 3, #{hybrid => false}) of
                {ok, Hits} ->
                    [{Score, P} || {Score, Id, _} <- Hits, Score >= MinScore,
                                   {ok, P} <- [get(Id)]];
                _ ->
                    []
            end
    end.

%% The instance's vector domain: valid as a domain name whatever the id is,
%% and distinct per id (ids may differ only in case or punctuation).
-spec domain(binary()) -> binary().
domain(Inst) ->
    Hash = binary:encode_hex(crypto:hash(sha256, Inst), lowercase),
    <<"proc-", (binary:part(Hash, 0, 20))/binary>>.

dir() ->
    case os:getenv("AGENTS_PROCEDURES_DIR") of
        D when is_list(D), D =/= "" -> D;
        _ -> application:get_env(agents, procedures_dir, undefined)   %% none: in memory
    end.

%% -- gen_server ---------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),          %% so terminate/2 writes the snapshot
    Dir = case ets_snapshot:usable_dir(dir()) of
        undefined ->
            logger:warning("[procedures] ~s not writable: procedures kept in memory only", [dir()]),
            undefined;
        D -> D
    end,
    _ = ets_snapshot:restore(?TAB, Dir, fun() ->
            ets:new(?TAB, [named_table, set, protected, {read_concurrency, true}]) end),
    %% fast_path's excursions already handed over to the model (per instance
    %% and metric, in memory: after a restart a peak is looked into once more)
    _ = case ets:info(fast_path_excursions) of
        undefined -> ets:new(fast_path_excursions, [named_table, set, public]);
        _ -> ok
    end,
    %% once the instances are loaded: merge procedures learned as duplicates
    %% before procedures were compared by signature and template
    erlang:send_after(application:get_env(agents, procedure_consolidate_after_ms, 5_000), self(), consolidate),
    {ok, #{dir => Dir, save_timer => undefined}}.

handle_call({put, #{<<"id">> := Id, <<"instance">> := Inst, <<"norm">> := Norm} = P}, _From, S) ->
    true = ets:insert(?TAB, {Id, Inst, Norm, P}),
    {reply, ok, schedule_save(S)};
handle_call({delete, Id}, _From, S) ->
    true = ets:delete(?TAB, Id),
    {reply, ok, schedule_save(S)};
handle_call({update, Id, Fun}, _From, S) ->
    case ets:lookup(?TAB, Id) of
        [{_, Inst, Norm, P}] ->
            New = (Fun(P))#{<<"id">> => Id, <<"instance">> => Inst, <<"norm">> => Norm},
            true = ets:insert(?TAB, {Id, Inst, Norm, New}),
            status_event(Inst, P, New),
            {reply, {ok, New}, schedule_save(S)};
        [] ->
            {reply, not_found, S}
    end;
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_request}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info(consolidate, S) ->
    _ = spawn(fun() -> catch fast_path:consolidate_all() end),
    {noreply, S};
handle_info(save, S) ->
    save(S),
    {noreply, S#{save_timer => undefined}};
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, S) -> save(S).
code_change(_OldVsn, S, _Extra) -> {ok, S}.

%% -- Internal -----------------------------------------------------------------

%% a procedure went live or was retired: an event (eagent_events)
status_event(Inst, #{<<"status">> := Old}, #{<<"status">> := New} = P) when Old =/= New,
                                                                       (New =:= <<"committed">> orelse
                                                                        New =:= <<"retired">>) ->
    eagent_events:emit(<<"procedure.", New/binary>>, Inst,
                       maps:with([<<"id">>, <<"example">>, <<"kind">>, <<"status">>, <<"reason">>, <<"uses">>,
                                  <<"model_runs">>], P#{<<"previous_status">> => Old})),
    %% a fleet member's new trusted procedure is offered to its siblings
    New =:= <<"committed">> andalso
        begin _ = spawn(fun() -> catch eagent_templates:offer(P) end), ok end;
status_event(_, _, _) ->
    ok.

schedule_save(#{dir := undefined} = S) -> S;
schedule_save(#{save_timer := undefined} = S) ->
    S#{save_timer => erlang:send_after(?SAVE_DELAY_MS, self(), save)};
schedule_save(S) -> S.

save(#{dir := undefined}) -> ok;
save(#{dir := Dir}) ->
    case ets_snapshot:save([?TAB], Dir) of
        ok -> ok;
        Err -> logger:warning("[procedures] snapshot to ~s failed: ~p", [Dir, Err])
    end.
