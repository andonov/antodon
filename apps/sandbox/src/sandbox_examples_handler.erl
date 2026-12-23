%%% sandbox_examples_handler.erl
%%% REST handler for sandbox examples - list and run over HTTP.
%%%
%%% GET  /api/v2/sandbox/examples            list all sandbox examples
%%% GET  /api/v2/sandbox/examples/:id        single example metadata
%%% POST /api/v2/sandbox/examples/:id/run    run example
%%%
%%% 503 when the sandbox application is not part of this release.
-module(sandbox_examples_handler).
-behaviour(cowboy_handler).
-export([init/2, sandbox_running/0]).

init(Req0, State) ->
    case sandbox_running() of
        true -> handle(Req0, State);
        false -> reply(503, #{error => <<"the sandbox is not part of this release">>}, Req0, State)
    end.

-spec sandbox_running() -> boolean().
sandbox_running() ->
    lists:keymember(sandbox, 1, application:which_applications()).

handle(Req0 = #{method := <<"GET">>}, State) ->
    case cowboy_req:binding(id, Req0) of
        undefined ->
            Examples = sandbox_examples:list(),
            reply(200, #{examples => Examples, count => length(Examples)}, Req0, State);
        Id ->
            All = sandbox_examples:list(),
            case [E || E <- All, maps:get(id, E) =:= Id] of
                [Ex] -> reply(200, Ex, Req0, State);
                []   -> reply(404, #{error => <<"not found">>}, Req0, State)
            end
    end;

handle(Req0 = #{method := <<"POST">>}, State) ->
    Id = cowboy_req:binding(id, Req0),
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    Params = case thoas:decode(Body) of {ok, M} -> M; _ -> #{} end,
    case Id of
        undefined ->
            reply(400, #{error => <<"missing id">>}, Req1, State);
        _ ->
            T0 = erlang:system_time(millisecond),
            case sandbox_examples:run(Id, Params) of
                {ok, Result} ->
                    reply(200, Result#{wall_ms => erlang:system_time(millisecond) - T0},
                          Req1, State);
                {error, Reason} ->
                    reply(500, #{error => Reason}, Req1, State)
            end
    end;

handle(Req0, State) ->
    reply(405, #{error => <<"method not allowed">>}, Req0, State).

reply(Status, Body, Req0, State) ->
    Req = cowboy_req:reply(Status,
        #{<<"content-type">> => <<"application/json">>},
        thoas:encode(Body), Req0),
    {ok, Req, State}.
