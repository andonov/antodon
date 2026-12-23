%% webhooks_handler.erl — /api/v1/webhooks: a team's (or the operator's)
%% webhooks (eagent_webhooks). A client token sees and changes only its own.
%%
%%   GET    /api/v1/webhooks              the hooks (no secrets)
%%   POST   /api/v1/webhooks              {url, events?, instances?} -> the hook
%%                                        with its secret (shown once)
%%   GET    /api/v1/webhooks/:id          one hook, with its last deliveries
%%   DELETE /api/v1/webhooks/:id
%%   POST   /api/v1/webhooks/:id/test     send a webhook.test event now
-module(webhooks_handler).
-export([init/2]).

-define(MAX_BODY, 64 * 1024).

init(Req0, State) ->
    Who = case nova_auth:client(Req0) of
        undefined -> #{owner => <<"operator">>, prefix => <<>>};
        #{name := N, prefix := P} -> #{owner => N, prefix => P}
    end,
    Req = handle(cowboy_req:method(Req0), cowboy_req:binding(id, Req0), cowboy_req:binding(action, Req0), Who, Req0),
    {ok, Req, State}.

handle(<<"GET">>, undefined, undefined, Who, Req) ->
    reply(200, #{webhooks => eagent_webhooks:list(Who), event_types => eagent_events:types()}, Req);
handle(<<"POST">>, undefined, undefined, Who, Req0) ->
    case cowboy_req:read_body(Req0, #{length => ?MAX_BODY}) of
        {more, _, Req1} -> reply(413, #{error => <<"body too large">>}, Req1);
        {ok, Body, Req1} ->
            case catch jsx:decode(Body, [return_maps]) of
                Spec when is_map(Spec) ->
                    case eagent_webhooks:create(Who, Spec) of
                        {ok, Hook} -> reply(201, #{webhook => Hook}, Req1);
                        {error, {invalid, F, Why}} -> reply(400, #{error => <<"invalid webhook">>, field => F, reason => Why}, Req1);
                        {error, too_many} -> reply(409, #{error => <<"too many webhooks">>}, Req1)
                    end;
                _ -> reply(400, #{error => <<"invalid json">>}, Req1)
            end
    end;
handle(<<"GET">>, Id, undefined, Who, Req) ->
    case eagent_webhooks:get(Who, Id) of
        {ok, H} -> reply(200, #{webhook => H}, Req);
        not_found -> reply(404, #{error => <<"unknown webhook">>}, Req)
    end;
handle(<<"DELETE">>, Id, undefined, Who, Req) ->
    case eagent_webhooks:delete(Who, Id) of
        ok -> reply(200, #{status => <<"deleted">>, id => Id}, Req);
        not_found -> reply(404, #{error => <<"unknown webhook">>}, Req)
    end;
handle(<<"POST">>, Id, <<"test">>, Who, Req) ->
    case eagent_webhooks:test(Who, Id) of
        ok -> reply(202, #{status => <<"sent">>, id => Id}, Req);
        not_found -> reply(404, #{error => <<"unknown webhook">>}, Req)
    end;
handle(_, _, _, _, Req) ->
    reply(405, #{error => <<"method not allowed">>}, Req).

reply(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req).
