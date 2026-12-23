%% admin_handler.erl — /api/v1/admin: the operator's maintenance calls.
%%
%%   POST /api/v1/admin/backup   a consistent backup of eagent's store
%%                               (eagent_db, mnesia:backup) into
%%                               <data>/backups/; -> {file, bytes, tables}
%%   GET  /api/v1/admin/store    the store's tables and their sizes
%% Not for client teams (nova_auth).
-module(admin_handler).
-export([init/2]).

init(Req0, State) ->
    Req = case {cowboy_req:method(Req0), cowboy_req:binding(action, Req0), eagent_db:enabled()} of
        {_, _, false} -> reply(503, #{error => <<"no store (AGENTS_DB_DIR not set)">>}, Req0);
        {<<"POST">>, <<"backup">>, true} ->
            Stamp = calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}]),
            Name = "eagent-" ++ [C || C <- Stamp, C =/= $:] ++ ".bup",
            File = filename:join([filename:dirname(eagent_db:dir()), "backups", Name]),
            case eagent_db:backup(File) of
                ok -> reply(200, #{file => list_to_binary(File), bytes => filelib:file_size(File),
                                   tables => maps:from_list(eagent_db:tables())}, Req0);
                {error, Why} -> reply(500, #{error => iolist_to_binary(io_lib:format("~0p", [Why]))}, Req0)
            end;
        {<<"GET">>, <<"store">>, true} ->
            reply(200, #{dir => list_to_binary(eagent_db:dir()), tables => maps:from_list(eagent_db:tables())}, Req0);
        _ ->
            reply(404, #{error => <<"not found">>}, Req0)
    end,
    {ok, Req, State}.

reply(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req).
