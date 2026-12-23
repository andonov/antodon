%% eagent_db.erl — eagent's durable store: Mnesia, on disk in
%% AGENTS_DB_DIR (e.g. /data/mnesia).
%%
%% The state tables stay in ETS for reads (procedures, alerts, approvals,
%% runs, metrics, events, golden sets, webhooks, templates, ...);
%% ets_snapshot puts them here: load/1 at start, sync/1 after changes.
%% Each ETS table has a Mnesia table db_<name> (disc_copies, the same type,
%% set or ordered_set) of {db_<name>, Key, Object}. sync writes only the rows
%% that changed since the last sync (by a hash of each row), in one
%% transaction, so a crash never leaves half a save.
%%
%% Backups: backup/1 (mnesia:backup: consistent while eagent writes), made
%% through POST /api/v1/admin/backup (maintenance/eagent_backup.sh). A
%% backup placed as <AGENTS_DB_DIR>.restore is installed at the next start
%% (mnesia:install_fallback) and renamed .restored.
-module(eagent_db).
-behaviour(gen_server).

-export([start_link/0, enabled/0, dir/0, load/1, sync/1, drop/1, select/2, count/1, backup/1, tables/0]).
-export([rename_node/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

%% above this many changed rows a sync writes in chunks (the first save of
%% a large table) instead of one transaction
-define(MAX_TRANSACTION, 10_000).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Is the store in use (AGENTS_DB_DIR set and Mnesia running)?
-spec enabled() -> boolean().
enabled() -> whereis(?MODULE) =/= undefined.

-spec dir() -> string() | undefined.
dir() ->
    case os:getenv("AGENTS_DB_DIR") of
        D when is_list(D), D =/= "" -> D;
        _ -> undefined
    end.

%% The rows stored for Tab (ETS objects).
-spec load(atom()) -> [tuple()].
load(Tab) -> gen_server:call(?MODULE, {load, Tab}, 300_000).

%% Write Tab's changes since the last sync.
-spec sync(atom()) -> ok | {error, term()}.
sync(Tab) -> gen_server:call(?MODULE, {sync, Tab}, 300_000).

%% Tab no longer kept in the store (its rows moved elsewhere, e.g. to a file):
%% its Mnesia table and its row hashes are dropped.
-spec drop(atom()) -> ok.
drop(Tab) -> gen_server:call(?MODULE, {drop, Tab}, 300_000).

%% Objects of Tab matching a match specification on them, e.g.
%% select(eagent_alerts, [{{'_', #{status => <<"open">>}}, [], ['$_']}]).
-spec select(atom(), ets:match_spec()) -> [tuple()].
select(Tab, Ms) ->
    MT = mtab(Tab),
    Objs = try mnesia:dirty_select(MT, [{{MT, '_', '$1'}, [], ['$1']}]) catch exit:{aborted, _} -> [] end,
    ets:match_spec_run(Objs, ets:match_spec_compile(Ms)).

-spec count(atom()) -> non_neg_integer().
count(Tab) ->
    try mnesia:table_info(mtab(Tab), size) catch exit:{aborted, _} -> 0 end.

%% A consistent backup of every table to File (mnesia:backup).
-spec backup(file:filename()) -> ok | {error, term()}.
backup(File) ->
    ok = filelib:ensure_dir(File),
    mnesia:backup(File).

%% The tables kept here, with their sizes.
-spec tables() -> [{atom(), non_neg_integer()}].
tables() ->
    [{T, mnesia:table_info(T, size)} || T <- mnesia:system_info(tables), T =/= schema].

%% A Mnesia database belongs to the node name it was made under: started
%% under another (a node joining a cluster: eagent_cluster, run.sh), it waits
%% for its tables forever. Run under the Old name, before eagent starts:
%% a backup of Dir (kept as Dir.before-<New>), with the node renamed Old ->
%% New, placed as Dir.restore, which init/1 installs at the next start.
-spec rename_node(string(), node(), node()) -> ok | {error, term()}.
rename_node(Dir, Old, New) when Old =:= node() ->
    ok = application:set_env(mnesia, dir, Dir),
    {ok, _} = application:ensure_all_started(mnesia),
    ok = mnesia:wait_for_tables(mnesia:system_info(tables), 300_000),
    Before = Dir ++ ".before-" ++ atom_to_list(New),
    ok = mnesia:backup(Before),
    stopped = mnesia:stop(),
    Switch = fun(N) when N =:= Old -> New; (N) -> N end,
    Copies = [ram_copies, disc_copies, disc_only_copies],
    Convert = fun({schema, db_nodes, Ns}, Acc) -> {[{schema, db_nodes, lists:map(Switch, Ns)}], Acc};
                 ({schema, version, V}, Acc) -> {[{schema, version, V}], Acc};
                 ({schema, cookie, {C, N}}, Acc) -> {[{schema, cookie, {C, Switch(N)}}], Acc};
                 ({schema, Tab, Create}, Acc) ->
                     {[{schema, Tab, [case lists:member(K, Copies) of
                                          true -> {K, lists:map(Switch, V)};
                                          false -> {K, V}
                                      end || {K, V} <- Create]}], Acc};
                 (Other, Acc) -> {[Other], Acc}
              end,
    case mnesia:traverse_backup(Before, Dir ++ ".restore", Convert, renamed) of
        {ok, renamed} -> ok;
        Err -> {error, Err}
    end.

%% -- gen_server ------------------------------------------------------------------

init([]) ->
    case dir() of
        undefined -> ignore;
        Dir ->
            ok = filelib:ensure_dir(filename:join(Dir, "x")),
            _ = application:load(mnesia),
            ok = application:set_env(mnesia, dir, Dir),
            Restore = Dir ++ ".restore",
            Fresh = not filelib:is_regular(filename:join(Dir, "schema.DAT")),
            case {filelib:is_regular(Restore), Fresh} of
                {true, _} ->
                    ok = mnesia:install_fallback(Restore),            %% into the dir set above
                    logger:notice("[eagent_db] restoring from ~s", [Restore]);
                {false, true} ->
                    ok = mnesia:create_schema([node()]);
                {false, false} ->
                    ok
            end,
            {ok, _} = application:ensure_all_started(mnesia),
            ok = mnesia:wait_for_tables(mnesia:system_info(tables), 300_000),
            _ = filelib:is_regular(Restore) andalso file:rename(Restore, Restore ++ "d"),
            logger:notice("[eagent_db] Mnesia in ~s: ~b tables", [Dir, length(tables())]),
            {ok, #{hashes => #{}}}
    end.

handle_call({load, Tab}, _From, #{hashes := H} = S) ->
    MT = mtab(Tab),
    Objs = case lists:member(MT, mnesia:system_info(tables)) of
        true -> mnesia:dirty_select(MT, [{{MT, '$1', '$2'}, [], [{{'$1', '$2'}}]}]);
        false -> []
    end,
    {reply, [O || {_, O} <- Objs], S#{hashes := H#{Tab => maps:from_list([{K, hash(O)} || {K, O} <- Objs])}}};
handle_call({sync, Tab}, _From, #{hashes := H} = S) ->
    Old = maps:get(Tab, H, #{}),
    case catch {ets:info(Tab, keypos), ets:tab2list(Tab), ets:info(Tab, type)} of
        {Pos, Objs, Type} when is_integer(Pos), is_list(Objs) ->
            MT = ensure_table(Tab, Type),
            New = maps:from_list([{element(Pos, O), {hash(O), O}} || O <- Objs]),
            Changed = [{K, O} || {K, {Hs, O}} <- maps:to_list(New), maps:get(K, Old, none) =/= Hs],
            Gone = [K || K <- maps:keys(Old), not maps:is_key(K, New)],
            case write(MT, Changed, Gone) of
                ok -> {reply, ok, S#{hashes := H#{Tab => maps:map(fun(_, {Hs, _}) -> Hs end, New)}}};
                Err ->
                    logger:warning("[eagent_db] saving ~s failed: ~0p", [Tab, Err]),
                    {reply, Err, S}
            end;
        Err ->
            {reply, {error, {no_table, Tab, Err}}, S}
    end;
handle_call({drop, Tab}, _From, #{hashes := H} = S) ->
    MT = mtab(Tab),
    _ = lists:member(MT, mnesia:system_info(tables)) andalso mnesia:delete_table(MT),
    {reply, ok, S#{hashes := maps:remove(Tab, H)}};
handle_call(_, _, S) -> {reply, {error, unknown_request}, S}.

handle_cast(_, S) -> {noreply, S}.
handle_info(_, S) -> {noreply, S}.
terminate(_, _) -> ok.
code_change(_, S, _) -> {ok, S}.

%% -- internal ----------------------------------------------------------------------

mtab(Tab) -> list_to_atom("db_" ++ atom_to_list(Tab)).

ensure_table(Tab, Type) ->
    MT = mtab(Tab),
    case lists:member(MT, mnesia:system_info(tables)) of
        true -> MT;
        false ->
            {atomic, ok} = mnesia:create_table(MT, [{attributes, [key, object]}, {disc_copies, [node()]},
                                                    {type, Type}, {record_name, MT}]),
            logger:notice("[eagent_db] table ~s (~s) created", [MT, Type]),
            MT
    end.

hash(O) -> erlang:md5(term_to_binary(O, [deterministic])).

write(_MT, [], []) -> ok;
write(MT, Changed, Gone) when length(Changed) + length(Gone) =< ?MAX_TRANSACTION ->
    case mnesia:transaction(fun() ->
             [mnesia:write({MT, K, O}) || {K, O} <- Changed],
             [mnesia:delete({MT, K}) || K <- Gone],
             ok
         end) of
        {atomic, ok} -> ok;
        {aborted, Why} -> {error, Why}
    end;
write(MT, Changed, Gone) ->
    %% a large first save: in chunks (each one atomic)
    logger:notice("[eagent_db] ~s: writing ~b rows in chunks", [MT, length(Changed) + length(Gone)]),
    Ops = [{w, K, O} || {K, O} <- Changed] ++ [{d, K} || K <- Gone],
    chunks(MT, Ops).

chunks(_MT, []) -> ok;
chunks(MT, Ops) ->
    {Now, Rest} = lists:split(min(?MAX_TRANSACTION, length(Ops)), Ops),
    case mnesia:transaction(fun() ->
             [case Op of {w, K, O} -> mnesia:write({MT, K, O}); {d, K} -> mnesia:delete({MT, K}) end
              || Op <- Now],
             ok
         end) of
        {atomic, ok} -> chunks(MT, Rest);
        {aborted, Why} -> {error, Why}
    end.
