%%% eagent_db_test.erl — the durable store (Mnesia): tables saved by their
%%% changes, back after a restart, earlier snapshot files moved in once,
%%% and a backup restored at the next start.
-module(eagent_db_test).
-include_lib("eunit/include/eunit.hrl").

-define(TAB, eagent_db_test_tab).
-define(ORD, eagent_db_test_ord).

db_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(Dir) -> [{timeout, 60, fun() -> store(Dir) end}] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/db_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    application:stop(mnesia),
    os:putenv("AGENTS_DB_DIR", filename:join(Dir, "mnesia")),
    Dir.

cleanup(Dir) ->
    catch gen_server:stop(eagent_db),
    application:stop(mnesia),
    application:unset_env(mnesia, dir),
    os:unsetenv("AGENTS_DB_DIR"),
    file:del_dir_r(Dir).

create() -> ets:new(?TAB, [named_table, set, public]).
create_ord() -> ets:new(?ORD, [named_table, ordered_set, public]).

start() -> {ok, P} = eagent_db:start_link(), unlink(P), P.

restart() ->
    gen_server:stop(eagent_db),
    application:stop(mnesia),
    start().

store(Dir) ->
    %% an earlier snapshot file, as eagent wrote them before the store
    create(),
    ets:insert(?TAB, [{<<"a">>, #{status => <<"open">>, n => 1}}, {<<"b">>, #{status => <<"resolved">>, n => 2}}]),
    ok = ets:tab2file(?TAB, filename:join(Dir, atom_to_list(?TAB) ++ ".ets")),
    ets:delete(?TAB),

    start(),
    ?assert(eagent_db:enabled()),
    migrated = ets_snapshot:restore(?TAB, Dir, fun create/0),
    ?assertEqual(2, ets:info(?TAB, size)),
    ?assert(filelib:is_regular(filename:join(Dir, atom_to_list(?TAB) ++ ".ets.migrated"))),
    ?assertEqual(2, eagent_db:count(?TAB)),

    %% changes: one updated, one deleted, one new
    ets:insert(?TAB, {<<"a">>, #{status => <<"acknowledged">>, n => 1}}),
    ets:delete(?TAB, <<"b">>),
    ets:insert(?TAB, {<<"c">>, #{status => <<"open">>, n => 3}}),
    ok = ets_snapshot:save([?TAB], Dir),
    ?assertEqual(2, eagent_db:count(?TAB)),
    ?assertEqual([{<<"c">>, #{status => <<"open">>, n => 3}}],
                 eagent_db:select(?TAB, [{{'_', #{status => <<"open">>}}, [], ['$_']}])),

    %% an ordered table keeps its order and type
    create_ord(),
    ets:insert(?ORD, [{{<<"d">>, 3}, x}, {{<<"d">>, 1}, y}, {{<<"d">>, 2}, z}]),
    ok = ets_snapshot:save([?ORD], Dir),

    %% a restart: the tables come back from the store
    Backup = filename:join(Dir, "backup.bup"),
    ok = eagent_db:backup(Backup),
    ets:delete(?TAB), ets:delete(?ORD),
    restart(),
    loaded = ets_snapshot:restore(?TAB, Dir, fun create/0),
    loaded = ets_snapshot:restore(?ORD, Dir, fun create_ord/0),
    ?assertEqual([{<<"a">>, #{status => <<"acknowledged">>, n => 1}}, {<<"c">>, #{status => <<"open">>, n => 3}}],
                 lists:sort(ets:tab2list(?TAB))),
    ?assertEqual([{<<"d">>, 1}, {<<"d">>, 2}, {<<"d">>, 3}], [K || {K, _} <- ets:tab2list(?ORD)]),

    %% later changes, then the backup restored at the next start
    ets:insert(?TAB, {<<"e">>, #{n => 5}}),
    ok = ets_snapshot:save([?TAB], Dir),
    ?assertEqual(3, eagent_db:count(?TAB)),
    ets:delete(?TAB), ets:delete(?ORD),
    gen_server:stop(eagent_db),
    application:stop(mnesia),
    Restore = filename:join(Dir, "mnesia") ++ ".restore",
    {ok, _} = file:copy(Backup, Restore),
    start(),
    ?assertEqual(2, eagent_db:count(?TAB)),
    ?assert(filelib:is_regular(Restore ++ "d")),

    %% a table kept as a file although the store runs (device_metrics): its rows
    %% move from the store to the file once, the store's copy is dropped
    File = filename:join(Dir, atom_to_list(?TAB) ++ ".ets"),
    ?assertNot(filelib:is_regular(File)),
    migrated = ets_snapshot:restore(?TAB, Dir, fun create/0, #{store => file}),
    ?assertEqual(2, ets:info(?TAB, size)),
    ?assert(filelib:is_regular(File)),
    ?assertNot(lists:member(db_eagent_db_test_tab, mnesia:system_info(tables))),
    ets:insert(?TAB, {<<"f">>, #{n => 6}}),
    ok = ets_snapshot:save([?TAB], Dir, #{store => file}),
    ?assertNot(lists:member(db_eagent_db_test_tab, mnesia:system_info(tables))),
    ets:delete(?TAB),
    loaded = ets_snapshot:restore(?TAB, Dir, fun create/0, #{store => file}),
    ?assertEqual(3, ets:info(?TAB, size)).
