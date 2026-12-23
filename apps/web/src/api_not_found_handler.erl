%% api_not_found_handler.erl — any /api path without a route: a JSON 404,
%% like the handlers' own errors.
-module(api_not_found_handler).
-export([init/2]).

init(Req0, State) ->
    Req = cowboy_req:reply(404, #{<<"content-type">> => <<"application/json">>},
                           jsx:encode(#{error => <<"not found">>,
                                        path => maps:get(eagent_api_path, Req0, cowboy_req:path(Req0))}),
                           Req0),
    {ok, Req, State}.
