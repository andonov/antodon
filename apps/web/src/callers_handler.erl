%% callers_handler.erl — the Caller Profiler's profiles (eagent_callers), the
%% operator's only (nova_auth gives client tokens none of this):
%%   GET    /api/v1/callers       every profiled caller
%%   GET    /api/v1/callers/:id   one: its dimensions, habits, confidence and
%%                                current behaviour parameters
%%   DELETE /api/v1/callers/:id   forget the caller entirely
-module(callers_handler).
-export([init/2]).

init(Req0, State) ->
    Id = cowboy_req:binding(id, Req0),
    Req = case {cowboy_req:method(Req0), Id} of
        {<<"GET">>, undefined} -> reply(200, #{callers => eagent_callers:list()}, Req0);
        {<<"GET">>, _} ->
            case eagent_callers:profile(Id) of
                {ok, P} -> reply(200, P, Req0);
                {error, not_found} -> reply(404, #{error => <<"no profile for this caller">>}, Req0)
            end;
        {<<"DELETE">>, I} when is_binary(I) ->
            ok = eagent_callers:forget(I),
            reply(200, #{status => <<"forgotten">>, caller => I}, Req0);
        _ -> reply(405, #{error => <<"GET, or DELETE a caller">>}, Req0)
    end,
    {ok, Req, State}.

reply(Code, Body, Req) ->
    cowboy_req:reply(Code, #{<<"content-type">> => <<"application/json">>, <<"cache-control">> => <<"no-store">>},
                     jsx:encode(Body), Req).
