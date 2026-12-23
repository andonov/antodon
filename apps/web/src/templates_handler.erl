%% templates_handler.erl — /api/v1/templates: instance templates and fleets
%% (eagent_templates). A client sees and uses only templates with its prefix.
%%
%%   GET    /api/v1/templates                 the templates
%%   PUT    /api/v1/templates/:tid            {profile (with {placeholders}), description?}
%%   GET    /api/v1/templates/:tid
%%   DELETE /api/v1/templates/:tid            (its instances stay)
%%   POST   /api/v1/templates/:tid/instances  {instances: [{id, vars?}]} -> per instance
%%                                            created | updated | error
%%   GET    /api/v1/templates/:tid/fleet      the instances made from it, with
%%                                            health, runs, procedures, metrics
-module(templates_handler).
-export([init/2]).

-define(MAX_BODY, 512 * 1024).

init(Req0, State) ->
    Client = nova_auth:client(Req0),
    Req = handle(cowboy_req:method(Req0), cowboy_req:binding(tid, Req0), cowboy_req:binding(action, Req0),
                 Client, Req0),
    {ok, Req, State}.

handle(<<"GET">>, undefined, undefined, Client, Req) ->
    reply(200, #{templates => eagent_templates:list(prefix(Client))}, Req);
handle(<<"PUT">>, Tid, undefined, _Client, Req0) when Tid =/= undefined ->
    with_json(Req0, fun(Spec, Req1) ->
        case eagent_templates:put_template(Tid, Spec) of
            {ok, T} -> reply(200, #{template => T}, Req1);
            {error, {invalid, F, Why}} -> reply(400, #{error => <<"invalid template">>, field => F, reason => Why}, Req1);
            {error, {missing_vars, Ms}} -> reply(400, #{error => <<"invalid template">>, missing => Ms}, Req1)
        end
    end);
handle(<<"GET">>, Tid, undefined, _Client, Req) ->
    case eagent_templates:get(Tid) of
        {ok, T} -> reply(200, #{template => T}, Req);
        not_found -> reply(404, #{error => <<"unknown template">>}, Req)
    end;
handle(<<"DELETE">>, Tid, undefined, _Client, Req) ->
    case eagent_templates:delete(Tid) of
        ok -> reply(200, #{status => <<"deleted">>, id => Tid}, Req);
        not_found -> reply(404, #{error => <<"unknown template">>}, Req)
    end;
handle(<<"POST">>, Tid, <<"instances">>, Client, Req0) ->
    with_json(Req0, fun(Body, Req1) ->
        Check = fun(P) -> device_profiles_handler:client_check(Client, P) end,
        case eagent_templates:instantiate(Tid, maps:get(<<"instances">>, Body, undefined), Check) of
            {ok, Results} -> reply(200, #{template => Tid, instances => Results}, Req1);
            {error, not_found} -> reply(404, #{error => <<"unknown template">>}, Req1);
            {error, {invalid, F, Why}} -> reply(400, #{error => <<"invalid request">>, field => F, reason => Why}, Req1)
        end
    end);
handle(<<"GET">>, Tid, <<"fleet">>, _Client, Req) ->
    case eagent_templates:get(Tid) of
        {ok, _} -> reply(200, #{template => Tid, instances => eagent_templates:fleet(Tid)}, Req);
        not_found -> reply(404, #{error => <<"unknown template">>}, Req)
    end;
handle(_, _, _, _, Req) ->
    reply(405, #{error => <<"method not allowed">>}, Req).

prefix(undefined) -> <<>>;
prefix(#{prefix := P}) -> P.

with_json(Req0, F) ->
    case cowboy_req:read_body(Req0, #{length => ?MAX_BODY}) of
        {more, _, Req1} -> reply(413, #{error => <<"body too large">>}, Req1);
        {ok, Body, Req1} ->
            case catch jsx:decode(Body, [return_maps]) of
                M when is_map(M) -> F(M, Req1);
                _ -> reply(400, #{error => <<"invalid json">>}, Req1)
            end
    end.

reply(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req).
