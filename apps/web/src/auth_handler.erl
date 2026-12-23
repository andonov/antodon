%% auth_handler.erl — signing in to eagent with a Gitea account (OAuth2 /
%% OpenID Connect, authorization code flow).
%%
%%   GET /auth/login?return=/eagents   -> Gitea's sign-in page
%%   GET /auth/callback?code&state     <- Gitea: the user is looked up, a session
%%                                        cookie (eagent_session) is set
%%   GET /auth/logout                  the session ends
%%
%% Who may sign in, and as whom (AGENTS_GITEA_USERS="user:team,user2:"):
%% team empty = a person with the operator's rights; a client team's name
%% (AGENTS_CLIENT_TOKENS) = that team's person (its instances, and deciding
%% its owners' requests). Gitea users not listed get a 403.
%% Settings: EAGENT_GITEA_URL (as the browser and eagent reach it),
%% EAGENT_GITEA_CLIENT_ID / _SECRET (the OAuth application), EAGENT_PUBLIC_URL
%% (eagent as the browser reaches it; the callback is <it>/auth/callback).
-module(auth_handler).
-export([init/2, enabled/0, users/0]).

-spec enabled() -> boolean().
enabled() -> env("EAGENT_GITEA_CLIENT_ID") =/= "" andalso env("EAGENT_GITEA_URL") =/= "".

init(Req0, State) ->
    Req = case {cowboy_req:binding(action, Req0), enabled()} of
        %% the sign-in page's: a token pasted, whether Gitea is there, signing out
        {<<"token">>, _} -> token(Req0);
        {<<"status">>, G} -> json(200, #{gitea => G}, Req0);
        {<<"logout">>, _} -> logout(Req0);
        {_, false} -> text(404, <<"Gitea sign-in is not set up.\n">>, Req0);
        {<<"login">>, true} -> login(Req0);
        {<<"callback">>, true} -> callback(Req0);
        _ -> text(404, <<"not found\n">>, Req0)
    end,
    {ok, Req, State}.

%% POST /auth/token {"token", "return"?}: the browser signs in with a token
%% (the operator's, a person's or a team's) without it in any URL: the
%% cookie is set, the answer says where to go.
token(Req0) ->
    case cowboy_req:method(Req0) of
        <<"POST">> ->
            {ok, Body, Req1} = cowboy_req:read_body(Req0, #{length => 4096}),
            In = case catch jsx:decode(Body, [return_maps]) of M when is_map(M) -> M; _ -> #{} end,
            Tok = string:trim(maps:get(<<"token">>, In, <<>>)),
            Ret = case maps:get(<<"return">>, In, <<>>) of
                <<"/", C, _/binary>> = R when C =/= $/ -> R;      %% a path on this site only
                <<"/">> -> <<"/">>;
                _ -> <<"/eagents">>
            end,
            case nova_auth:known_token(Tok) of
                true ->
                    {Name, Attrs} = nova_auth:cookie(),
                    Req2 = cowboy_req:set_resp_cookie(Name, Tok, Req1, Attrs),
                    json(200, #{go => Ret}, Req2);
                false ->
                    timer:sleep(500),                          %% guessing is slow
                    json(401, #{error => <<"That token is not one eagent knows.">>}, Req1)
            end;
        _ -> json(405, #{error => <<"POST only">>}, Req0)
    end.

json(Code, Body, Req) ->
    cowboy_req:reply(Code, #{<<"content-type">> => <<"application/json">>, <<"cache-control">> => <<"no-store">>},
                     jsx:encode(Body), Req).

login(Req) ->
    Ret = case proplists:get_value(<<"return">>, cowboy_req:parse_qs(Req)) of
        <<"/", _/binary>> = R -> R;            %% a path on this site only
        _ -> <<"/eagents">>
    end,
    St = eagent_sessions:new_state(Ret),
    Qs = uri_string:compose_query([{"client_id", env("EAGENT_GITEA_CLIENT_ID")},
                                   {"redirect_uri", redirect_uri()}, {"response_type", "code"},
                                   {"scope", "openid profile email"}, {"state", binary_to_list(St)}]),
    cowboy_req:reply(302, #{<<"location">> => list_to_binary(env("EAGENT_GITEA_URL") ++ "/login/oauth/authorize?" ++ Qs)},
                     <<>>, Req).

callback(Req) ->
    Qs = cowboy_req:parse_qs(Req),
    case {eagent_sessions:take_state(proplists:get_value(<<"state">>, Qs)), proplists:get_value(<<"code">>, Qs)} of
        {{ok, Ret}, Code} when is_binary(Code) ->
            case user(Code) of
                {ok, Login} ->
                    case identity(Login) of
                        none ->
                            logger:notice("[auth] Gitea user ~s may not sign in to eagent", [Login]),
                            text(403, <<"Your Gitea account (", Login/binary, ") may not sign in to eagent. "
                                        "Ask the operator.\n">>, Req);
                        Who ->
                            logger:notice("[auth] ~s signed in with Gitea", [Login]),
                            Req1 = cowboy_req:set_resp_cookie(<<"eagent_session">>, eagent_sessions:create(Who), Req,
                                       #{http_only => true, same_site => lax, path => <<"/">>, max_age => 12 * 3600}),
                            cowboy_req:reply(302, #{<<"location">> => Ret}, <<>>, Req1)
                    end;
                {error, Why} ->
                    logger:warning("[auth] Gitea sign-in failed: ~0p", [Why]),
                    text(502, <<"Gitea sign-in failed; try again.\n">>, Req)
            end;
        _ ->
            text(400, <<"This sign-in link has expired; start again at /auth/login.\n">>, Req)
    end.

logout(Req) ->
    Sid = try proplists:get_value(<<"eagent_session">>, cowboy_req:parse_cookies(Req)) catch _:_ -> undefined end,
    eagent_sessions:delete(Sid),
    Req1 = cowboy_req:set_resp_cookie(<<"eagent_session">>, <<>>, Req, #{path => <<"/">>, max_age => 0}),
    %% a token's sign-in too (the sign-in page, or /?token=)
    {Name, Attrs} = nova_auth:cookie(),
    Req2 = cowboy_req:set_resp_cookie(Name, <<>>, Req1, Attrs#{max_age => 0}),
    cowboy_req:reply(302, #{<<"location">> => <<"/login?signed_out=1">>}, <<>>, Req2).

%% The Gitea login name for an authorization code.
user(Code) ->
    Body = uri_string:compose_query([{"client_id", env("EAGENT_GITEA_CLIENT_ID")},
                                     {"client_secret", env("EAGENT_GITEA_CLIENT_SECRET")},
                                     {"code", binary_to_list(Code)}, {"grant_type", "authorization_code"},
                                     {"redirect_uri", redirect_uri()}]),
    Base = env("EAGENT_GITEA_URL"),
    case outbound_policy:request(post, {Base ++ "/login/oauth/access_token", [{"accept", "application/json"}],
                                        "application/x-www-form-urlencoded", Body},
                                 [{timeout, 10_000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, TokJson}} ->
            case catch json:decode(TokJson) of
                #{<<"access_token">> := Tok} ->
                    case outbound_policy:request(get, {Base ++ "/login/oauth/userinfo",
                                                       [{"authorization", "Bearer " ++ binary_to_list(Tok)}]},
                                                 [{timeout, 10_000}], [{body_format, binary}]) of
                        {ok, {{_, 200, _}, _, Info}} ->
                            case catch json:decode(Info) of
                                #{<<"preferred_username">> := L} when is_binary(L) -> {ok, L};
                                Other -> {error, {userinfo, Other}}
                            end;
                        Other -> {error, {userinfo, Other}}
                    end;
                Other -> {error, {token, Other}}
            end;
        {ok, {{_, S, _}, _, B}} -> {error, {token, S, B}};
        Err -> {error, Err}
    end.

%% {person, Name} or {client, C#{person => Name}} for a Gitea login, or none.
identity(Login) ->
    case lists:keyfind(Login, 1, users()) of
        {_, <<>>} -> {person, Login};
        {_, Team} -> nova_auth:team_person(Team, Login);
        false -> none
    end.

-spec users() -> [{binary(), binary()}].
users() ->
    [{list_to_binary(U), list_to_binary(T)}
     || E <- string:split(env("AGENTS_GITEA_USERS"), ",", all),
        [U, T] <- [string:split(string:trim(E), ":")], U =/= ""].

redirect_uri() -> string:trim(env("EAGENT_PUBLIC_URL"), trailing, "/") ++ "/auth/callback".

env(K) -> os:getenv(K, "").

text(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"text/plain; charset=utf-8">>}, Body, Req).
