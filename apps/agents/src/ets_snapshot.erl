%% ets_snapshot.erl
%% Persist named ETS tables: in eagent's store (eagent_db, Mnesia) when it
%% runs (AGENTS_DB_DIR), else as files (ets:tab2file / file2tab).
%%
%% With the store: restore/3 creates the table (Create) and loads its rows;
%% a table not in the store yet is loaded from its earlier file
%% (<Dir>/<Tab>.ets), written to the store and the file renamed .migrated.
%% save/2 writes the changed rows in one transaction.
%%
%% restore/4 and save/3 with #{store => file}: files even when the store runs, for
%% tables too large and too short-lived for it (device_metrics' readings: Mnesia's
%% disc_copies keep every row in memory a second time, and each sync copies and
%% hashes the whole table; at 10,000 devices it ran out of memory,
%% satellite-swarm-eagents 2026-12-05). A table that is in the store and has no
%% file yet is moved from the store to the file once, and dropped from the store.
%%
%% With files: restore/3 loads <Dir>/<Tab>.ets if present (the table is
%% created by the load, owned by the caller); otherwise, or if the file is
%% unreadable (kept as .bad for inspection), it calls Create. save/2 writes
%% each table to a temporary file and renames it, so a crash mid-write
%% never leaves a half-written snapshot.
-module(ets_snapshot).

-export([restore/3, restore/4, save/2, save/3, usable_dir/1]).

-spec restore(atom(), string() | undefined, fun(() -> term())) -> loaded | created | migrated.
restore(Tab, Dir, Create) -> restore(Tab, Dir, Create, #{}).

-spec restore(atom(), string() | undefined, fun(() -> term()), map()) -> loaded | created | migrated.
restore(Tab, Dir, Create, #{store := file}) ->
    case {restore_file(Tab, Dir, Create), eagent_db:enabled()} of
        {created, true} ->
            case eagent_db:load(Tab) of
                [_ | _] = Rows ->
                    ets:insert(Tab, Rows),
                    ok = save_file([Tab], Dir),
                    ok = eagent_db:drop(Tab),
                    logger:notice("[ets_snapshot] ~s: ~b rows moved from the store to ~s",
                                  [Tab, length(Rows), file(Dir, Tab)]),
                    migrated;
                [] -> created
            end;
        {R, _} -> R
    end;
restore(Tab, Dir, Create, _) ->
    case eagent_db:enabled() of
        true -> restore_db(Tab, Dir, Create);
        false -> restore_file(Tab, Dir, Create)
    end.

restore_db(Tab, Dir, Create) ->
    case eagent_db:load(Tab) of
        [_ | _] = Rows ->
            _ = Create(),
            ets:insert(Tab, Rows),
            loaded;
        [] ->
            case Dir =/= undefined andalso restore_file(Tab, Dir, Create) of
                loaded ->
                    ok = eagent_db:sync(Tab),
                    File = file(Dir, Tab),
                    _ = file:rename(File, File ++ ".migrated"),
                    logger:notice("[ets_snapshot] ~s: ~b rows moved from ~s to the store",
                                  [Tab, ets:info(Tab, size), File]),
                    migrated;
                created -> created;
                false -> _ = Create(), created
            end
    end.

restore_file(Tab, undefined, Create) ->
    _ = Create(), _ = Tab, created;
restore_file(Tab, Dir, Create) ->
    File = file(Dir, Tab),
    case filelib:is_regular(File) of
        false -> _ = Create(), created;
        true ->
            case ets:file2tab(File, [{verify, true}]) of
                {ok, Tab} -> loaded;
                Other ->
                    logger:warning("[ets_snapshot] cannot load ~s (~p); starting empty", [File, Other]),
                    _ = file:rename(File, File ++ ".bad"),
                    catch ets:delete(Tab),
                    _ = Create(),
                    created
            end
    end.

-spec save([atom()], string() | undefined) -> ok | {error, term()}.
save(Tabs, Dir) -> save(Tabs, Dir, #{}).

-spec save([atom()], string() | undefined, map()) -> ok | {error, term()}.
save(Tabs, Dir, #{store := file}) -> save_file(Tabs, Dir);
save(Tabs, Dir, _) ->
    case eagent_db:enabled() of
        true -> lists:foldl(fun(Tab, ok) -> eagent_db:sync(Tab); (_, Err) -> Err end, ok, Tabs);
        false -> save_file(Tabs, Dir)
    end.

save_file(_Tabs, undefined) ->
    ok;
save_file(Tabs, Dir) ->
    lists:foldl(fun
        (Tab, ok) ->
            File = file(Dir, Tab),
            Tmp = File ++ ".tmp",
            case ets:tab2file(Tab, Tmp, [{extended_info, [object_count]}]) of
                ok    -> file:rename(Tmp, File);
                Error -> Error
            end;
        (_, Error) -> Error
    end, ok, Tabs).

%% Dir if it exists or can be created and written, else undefined.
-spec usable_dir(string() | undefined) -> string() | undefined.
usable_dir(undefined) -> undefined;
usable_dir(Dir) ->
    Probe = filename:join(Dir, ".write_probe"),
    case filelib:ensure_dir(Probe) =:= ok andalso file:write_file(Probe, <<>>) =:= ok of
        true  -> _ = file:delete(Probe), Dir;
        false -> undefined
    end.

file(Dir, Tab) -> filename:join(Dir, atom_to_list(Tab) ++ ".ets").
