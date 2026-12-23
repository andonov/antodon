%%% nova_auth.erl
%%% Cowboy middleware: every request to the nova_frontend listener must carry
%%% the API token, except the health-check paths in ?PUBLIC_PATHS.
%%%
%%% The token is accepted from, in order:
%%%   - Authorization: Bearer <token>        (API clients, curl)
%%%   - Cookie agents_token=<token>          (browser pages + their WebSockets)
%%%   - ?token=<token> query parameter       (first browser visit; a plain GET
%%%     is answered with the cookie and a redirect that drops the parameter)
%%%
%%% The token comes from the AGENTS_API_TOKEN env var, else the nova_frontend
%%% `api_token` app env. With neither set, a random token is generated at
%%% startup and logged once, so a local run still works out of the box.
%%%
%%% Client tokens (AGENTS_CLIENT_TOKENS="name:prefix:token,..."; each token
%%% at least 32 characters) are for other teams' services, as Bearer tokens
%%% only: they reach the instances whose id starts with their prefix (create,
%%% change, chat, feedback, procedures, metrics), knowledge domains with that
%%% prefix, read-only dashboard data and the list of instances; nothing else
%%% (403). The request then carries eagent_client => #{name, prefix} for the
%%% handlers (client/1).
%%%
%%% AGENTS_METRICS_TOKEN (at least 32 characters), as a Bearer token, opens
%%% GET /metrics only: for a scraper that needs nothing else.
-module(nova_auth).
-behaviour(cowboy_middleware).

-export([execute/2, init_token/0, known_token/1, cookie/0, client/1, person/1, team_person/2, client_allowed/3, client_query_ok/3]).

-define(TOKEN_KEY,   {?MODULE, token}).
-define(METRICS_KEY, {?MODULE, metrics_token}).
-define(COOKIE,      <<"agents_token">>).
-define(MIN_LENGTH,  16).
%% "/" only redirects (eagent_home_handler: to EAGENT_HOME, e.g. the chat)
-define(PUBLIC_PATHS, [<<"/health">>, <<"/api/health">>, <<"/">>]).

%% Called once from nova_frontend_sup before the listener starts.
-spec init_token() -> ok.
init_token() ->
    Token = case configured_token() of
        undefined -> kept_token();
        T when byte_size(T) < ?MIN_LENGTH ->
            erlang:error({api_token_too_short, ?MIN_LENGTH});
        T ->
            T
    end,
    persistent_term:put(?TOKEN_KEY, Token),
    persistent_term:erase({?MODULE, clients}),       %% read again from the env
    persistent_term:erase({?MODULE, people}),
    persistent_term:put(?METRICS_KEY, metrics_token()),
    ok.

%% Without AGENTS_API_TOKEN: one made once and kept in the data directory
%% (admin_token, mode 600), so it is the same after a restart, and never
%% written to the log. Without a data directory: one for this run, logged.
kept_token() ->
    case os:getenv("AGENTS_DATA_DIR") of
        Dir when is_list(Dir), Dir =/= "" ->
            File = filename:join(Dir, "admin_token"),
            case file:read_file(File) of
                {ok, B} when byte_size(B) >= ?MIN_LENGTH -> string:trim(B);
                _ ->
                    T = binary:encode_hex(crypto:strong_rand_bytes(32), lowercase),
                    ok = filelib:ensure_dir(File),
                    ok = file:write_file(File, T),
                    _ = file:change_mode(File, 8#600),
                    logger:notice("[nova_auth] No AGENTS_API_TOKEN set: made one, kept in ~s (the admin "
                                  "dashboard /eagents and the API need it)", [File]),
                    T
            end;
        _ ->
            T = binary:encode_hex(crypto:strong_rand_bytes(32), lowercase),
            logger:notice("[nova_auth] No AGENTS_API_TOKEN set; generated one for this run: ~s", [T]),
            T
    end.

metrics_token() ->
    case os:getenv("AGENTS_METRICS_TOKEN", "") of
        "" -> undefined;
        T when length(T) >= 32 -> list_to_binary(T);
        _ ->
            logger:warning("[nova_auth] ignoring AGENTS_METRICS_TOKEN: shorter than 32 characters"),
            undefined
    end.

execute(Req, Env) ->
    Path = cowboy_req:path(Req),
    %% signing in with Gitea (auth_handler) needs no token
    %% "/?token=..." is how a browser signs in (the cookie is set by check/2):
    %% "/" is open only without a token in its query
    Open = case Path of
        <<"/">> -> query_token(Req) =:= undefined;
        _ -> lists:member(Path, ?PUBLIC_PATHS) orelse binary:match(Path, <<"/auth/">>) =:= {0, 6}
                 orelse public_prefix(Path)
    end,
    case Open of
        true  -> {ok, Req, Env};
        false -> check(Req, Env)
    end.

%% The public chats (public_handler checks each instance allows one), their
%% page, and the sign-in page: no token needed; and the paths a domain's
%% extension makes public (eagent_ext: the Averato Messenger's API takes its own
%% keys; buyers pay what instances sell), only in a release that has it.
public_prefix(Path) ->
    lists:any(fun(P) -> binary:longest_common_prefix([Path, P]) =:= byte_size(P) end,
              [<<"/api/public/">>, <<"/public/">>, <<"/login">>] ++ eagent_ext:public_prefixes()).

%% Is Token one eagent accepts (the operator's, a person's or a team's)?
%% For the sign-in page (auth_handler: POST /auth/token).
-spec known_token(binary()) -> boolean().
known_token(Token) when is_binary(Token), byte_size(Token) >= ?MIN_LENGTH ->
    valid(Token, persistent_term:get(?TOKEN_KEY)) orelse identity(Token) =/= none;
known_token(_) ->
    false.

%% The browser's sign-in cookie: its name and attributes.
-spec cookie() -> {binary(), map()}.
cookie() -> {?COOKIE, #{http_only => true, same_site => strict, path => <<"/">>}}.

%% -- Internal ---------------------------------------------------------------

check(Req, Env) ->
    Token = persistent_term:get(?TOKEN_KEY),
    Bearer = bearer_token(Req),
    Cookie = cookie_token(Req),
    Query = query_token(Req),
    case valid(Bearer, Token) orelse valid(Cookie, Token) of
        true -> {ok, Req, Env};
        false ->
            case is_metrics(Req) andalso valid(Bearer, persistent_term:get(?METRICS_KEY, undefined)) of
                true -> {ok, Req, Env};
                false -> check_other(Req, Env, Token, Bearer, Cookie, Query)
            end
    end.

is_metrics(Req) ->
    cowboy_req:path(Req) =:= <<"/metrics">> andalso cowboy_req:method(Req) =:= <<"GET">>.

%% The operator's query token (browsers), else a person's or a client's
%% token: as Bearer, as the cookie (a browser), or once as ?token=
%% (answered with the cookie, like the operator's).
check_other(Req, Env, Token, Bearer, Cookie, Query) ->
    case valid(Query, Token) of
        true -> accept_query_token(Req, Env, Token);
        false ->
            %% a browser signed in with Gitea: its session (auth_handler)
            Session = session(Req),
            case {identity(Bearer), first(identity(Cookie), Session), identity(Query)} of
                {none, none, none} -> {stop, unauthorized(Req)};
                {none, none, Who} ->
                    %% a first browser visit sets the cookie; anything else is checked
                    case cowboy_req:method(Req) =:= <<"GET">> andalso not is_websocket(Req) of
                        true -> accept_query_token(Req, Env, Query);
                        false -> as(Req, Env, Who)
                    end;
                {none, Who, _} -> as(Req, Env, Who);
                {Who, _, _} -> as(Req, Env, Who)
            end
    end.

%% A person or client token: {person, Name} (the operator's rights, named),
%% {client, C} (a team; C has person => Name for a team's person), or none.
identity(undefined) -> none;
identity(Tok) ->
    case [W || {T, W} <- people_tokens(), valid(Tok, T)] of
        [{person, _} = W | _] -> W;
        [{team_person, Name, Team} | _] -> team_person(Team, Name);
        [] ->
            case client_of(Tok) of
                none -> none;
                C -> {client, C}
            end
    end.

first(none, B) -> B;
first(A, _) -> A.

session(Req) ->
    Sid = try proplists:get_value(<<"eagent_session">>, cowboy_req:parse_cookies(Req)) catch _:_ -> undefined end,
    case catch eagent_sessions:lookup(Sid) of
        {person, _} = W -> W;
        {client, _} = W -> W;
        _ -> none
    end.

%% A team's person: {client, C} of the client team named Team, with the
%% person's name, or none (no such team).
-spec team_person(binary(), binary()) -> {client, map()} | none.
team_person(Team, Name) ->
    case [C || {_, #{name := N} = C} <- client_tokens(), N =:= Team] of
        [C | _] -> {client, C#{person => Name}};
        [] -> none
    end.

as(Req, Env, {person, Name}) -> {ok, Req#{eagent_person => Name}, Env};
as(Req, Env, {client, C}) -> client_request(Req, Env, C).

client_request(Req, Env, #{prefix := Prefix} = C) ->
    Path = cowboy_req:path(Req),
    case (client_allowed(cowboy_req:method(Req), Path, Prefix) orelse person_allowed(C, cowboy_req:method(Req), Path))
         andalso client_query_ok(Path, Req, Prefix) of
        true ->
            case eagent_limits:take(maps:get(name, C), requests) of
                ok -> {ok, Req#{eagent_client => C}, Env};
                {limited, Retry, Limit} -> {stop, too_many(Req, requests, Retry, Limit)}
            end;
        false -> {stop, forbidden(Req, C)}
    end.

too_many(Req, Kind, Retry, Limit) ->
    cowboy_req:reply(429, #{<<"content-type">> => <<"application/json">>,
                            <<"retry-after">> => integer_to_binary(Retry)},
                     jsx:encode(#{error => <<"rate limited">>, limit => Kind, per_window => Limit,
                                  retry_after_s => Retry}), Req).

%% A team's person may also decide its owners' requests and acknowledge its
%% alerts (the handlers check the instance is the team's).
person_allowed(#{person := _}, <<"POST">>, Path) ->
    case binary:split(Path, <<"/">>, [global, trim_all]) of
        [<<"api">>, <<"eagents">>, <<"approvals">>, _, A] -> A =:= <<"approve">> orelse A =:= <<"reject">>;
        [<<"api">>, <<"eagents">>, <<"alerts">>, _, <<"ack">>] -> true;
        _ -> false
    end;
person_allowed(_, _, _) -> false.

%% Who decides: the person behind the token (a person's token, or a team
%% person's), else undefined (the operator's token: the name given is used).
-spec person(cowboy_req:req()) -> binary() | undefined.
person(Req) ->
    case Req of
        #{eagent_person := N} -> N;
        #{eagent_client := #{person := N}} -> N;
        _ -> undefined
    end.

%% The client a request came from (a client token), or undefined.
-spec client(cowboy_req:req()) -> #{name := binary(), prefix := binary()} | undefined.
client(Req) -> maps:get(eagent_client, Req, undefined).

client_of(undefined) -> none;
client_of(Bearer) ->
    case [C || {T, C} <- client_tokens(), valid(Bearer, T)] of
        [C | _] -> C;
        [] -> none
    end.

%% What a client token may reach (Method, Path, its instance prefix).
-spec client_allowed(binary(), binary(), binary()) -> boolean().
client_allowed(M, Path, Prefix) ->
    Mine = fun(Id) -> is_prefixed(Id, Prefix) end,
    case binary:split(Path, <<"/">>, [global, trim_all]) of
        [<<"api">>, <<"v1">>, <<"openapi.json">>] -> M =:= <<"GET">>;
        [<<"api">>, <<"profiles">>] -> M =:= <<"GET">>;
        %% the dashboard, scoped to the team's instances (its data handlers filter)
        [<<"eagents">> | _] -> M =:= <<"GET">>;
        [<<"api">>, <<"whoami">>] -> M =:= <<"GET">>;
        %% A2A: a team's own instances (a2a_handler keeps /a2a's tenant and the
        %% node's card to them too)
        [<<"a2a">>, Id | _] -> Mine(Id);
        [<<"a2a">>] -> M =:= <<"POST">>;
        [<<".well-known">>, <<"agent-card.json">>] -> M =:= <<"GET">>;
        %% the handler keeps a client to its own webhooks
        [<<"api">>, <<"webhooks">> | _] -> true;
        %% templates: listed filtered by their handler; a client's ids have its prefix
        [<<"api">>, <<"templates">>] -> M =:= <<"GET">>;
        [<<"api">>, <<"templates">>, Tid | _] -> Mine(Tid);
        [<<"api">>, <<"profiles">>, Id | _] -> Mine(Id);
        [<<"api">>, <<"devices">>, Id, <<"metrics">>] -> Mine(Id);
        %% the domain is in the body: vector_kb_handler checks it
        [<<"api">>, <<"knowledge">>, <<"vector">>, Op] when Op =:= <<"ingest">>; Op =:= <<"index">>;
                                                         Op =:= <<"search">> -> M =:= <<"POST">>;
        [<<"api">>, <<"knowledge">>, <<"vector">>, Dom | _] -> Mine(Dom);
        [<<"api">>, <<"eagents">>, What] when What =:= <<"stats">>; What =:= <<"alerts">>;
                                              What =:= <<"approvals">>; What =:= <<"runs">>;
                                              What =:= <<"map">>; What =:= <<"monitor">> -> M =:= <<"GET">>;
        %% a domain's paths (eagent_ext client_paths: commerce's, its handler keeping to the prefix)
        Segs -> lists:any(fun({Pre, Ms}) -> lists:prefix(Pre, Segs) andalso lists:member(M, Ms) end,
                          eagent_ext:client_paths())
    end.

%% Dashboard reads for a client: an ?instance= must be one of its own;
%% without it the handlers keep to its prefix (eagent_scope), as they do for
%% the instance list and the owners map (client/1).
client_query_ok(Path, Req, Prefix) ->
    case binary:split(Path, <<"/">>, [global, trim_all]) of
        [<<"api">>, <<"eagents">>, What] when What =:= <<"stats">>; What =:= <<"alerts">>;
                                              What =:= <<"approvals">>; What =:= <<"runs">>;
                                              What =:= <<"monitor">> ->
            %% without ?instance= the handler keeps to the client's prefix
            case catch proplists:get_value(<<"instance">>, cowboy_req:parse_qs(Req)) of
                I when is_binary(I), I =/= <<>> -> is_prefixed(I, Prefix);
                _ -> true
            end;
        _ -> true
    end.

is_prefixed(Id, Prefix) ->
    byte_size(Id) > byte_size(Prefix) andalso binary:part(Id, 0, byte_size(Prefix)) =:= Prefix.

%% [{Token, #{name, prefix}}] from AGENTS_CLIENT_TOKENS, read once.
client_tokens() ->
    case persistent_term:get({?MODULE, clients}, undefined) of
        undefined ->
            L = parse_clients(os:getenv("AGENTS_CLIENT_TOKENS", "")),
            persistent_term:put({?MODULE, clients}, L),
            L;
        L -> L
    end.

%% AGENTS_PEOPLE_TOKENS="name:team:token,...": a person's own token (at least
%% 32 characters). Team empty: the operator's rights; a team (a client's
%% name in AGENTS_CLIENT_TOKENS): that team's, plus deciding its owners'
%% requests. Decisions then record the person.
people_tokens() ->
    case persistent_term:get({?MODULE, people}, undefined) of
        undefined ->
            L = lists:filtermap(fun(Entry) ->
                    case string:split(string:trim(Entry), ":", all) of
                        [Name, "", Tok] when length(Tok) >= 32, Name =/= "" ->
                            {true, {list_to_binary(Tok), {person, list_to_binary(Name)}}};
                        [Name, Team, Tok] when length(Tok) >= 32, Name =/= "" ->
                            {true, {list_to_binary(Tok), {team_person, list_to_binary(Name), list_to_binary(Team)}}};
                        [""] -> false;
                        _ ->
                            logger:warning("[nova_auth] ignoring a malformed AGENTS_PEOPLE_TOKENS entry (name:team:token, token >= 32 chars)"),
                            false
                    end
                end, string:split(os:getenv("AGENTS_PEOPLE_TOKENS", ""), ",", all)),
            persistent_term:put({?MODULE, people}, L),
            L;
        L -> L
    end.

parse_clients(S) ->
    lists:filtermap(fun(Entry) ->
        case string:split(string:trim(Entry), ":", all) of
            [Name, Prefix, Tok] when length(Tok) >= 32, Name =/= "", Prefix =/= "" ->
                {true, {list_to_binary(Tok), #{name => list_to_binary(Name), prefix => list_to_binary(Prefix)}}};
            [""] -> false;
            _ ->
                logger:warning("[nova_auth] ignoring a malformed AGENTS_CLIENT_TOKENS entry (name:prefix:token, token >= 32 chars)"),
                false
        end
    end, string:split(S, ",", all)).

forbidden(Req, #{name := Name, prefix := Prefix}) ->
    cowboy_req:reply(403, #{<<"content-type">> => <<"application/json">>},
                     jsx:encode(#{error => <<"forbidden">>, client => Name,
                                  allowed => <<"instances, metrics and knowledge domains starting with \"",
                                               Prefix/binary, "\"; dashboard data with ?instance= one of them">>}), Req).

%% A browser GET with ?token= gets the cookie and is redirected to the same
%% URL without the token, so it doesn't linger in history or Referer headers.
%% WebSocket upgrades and other methods just proceed.
accept_query_token(Req, Env, Token) ->
    case cowboy_req:method(Req) =:= <<"GET">> andalso not is_websocket(Req) of
        true ->
            Req1 = cowboy_req:set_resp_cookie(?COOKIE, Token, Req,
                       #{http_only => true, same_site => strict, path => <<"/">>}),
            Rest = [KV || {K, _} = KV <- cowboy_req:parse_qs(Req), K =/= <<"token">>],
            %% the path as asked (/api/v1/... before eagent_api_v1 rewrote it)
            Path = maps:get(eagent_api_path, Req, cowboy_req:path(Req)),
            Location = case Rest of
                [] -> Path;
                _  -> [Path, $?, cow_qs:qs(Rest)]
            end,
            {stop, cowboy_req:reply(302, #{<<"location">> => iolist_to_binary(Location)}, Req1)};
        false ->
            {ok, Req, Env}
    end.

unauthorized(Req) ->
    Headers = #{<<"www-authenticate">> => <<"Bearer">>},
    case wants_html(Req) andalso cowboy_req:method(Req) =:= <<"GET">> of
        true ->
            %% a browser opening a page: the sign-in page, then back here
            Path = maps:get(eagent_api_path, Req, cowboy_req:path(Req)),
            Back = case cowboy_req:qs(Req) of <<>> -> Path; Q -> <<Path/binary, "?", Q/binary>> end,
            %% an extension's sign-in page, when one answers for this request (eagent_ext sign_in)
            SignIn = case eagent_ext:sign_in(Req) of default -> <<"/login">>; P -> P end,
            cowboy_req:reply(302, #{<<"location">> => <<SignIn/binary, "?return=", (uri_string:quote(Back))/binary>>}, Req);
        false -> unauthorized1(Req, Headers)
    end.

unauthorized1(Req, Headers) ->
    case wants_html(Req) of
        true ->
            cowboy_req:reply(401, Headers#{<<"content-type">> => <<"text/html; charset=utf-8">>},
                [<<"<!doctype html><title>Unauthorized</title>"
                   "<h1>Unauthorized</h1>">>,
                 case catch auth_handler:enabled() of
                     true -> [<<"<p><a href=\"/auth/login?return=">>, cowboy_req:path(Req),
                              <<"\">Sign in with Gitea</a></p>">>];
                     _ -> <<>>
                 end,
                 <<"<p>Or open this page once with "
                   "<code>?token=&lt;your eagent token&gt;</code> appended to the URL.</p>">>],
                Req);
        false ->
            cowboy_req:reply(401, Headers#{<<"content-type">> => <<"application/json">>},
                <<"{\"error\":\"unauthorized\"}">>, Req)
    end.

bearer_token(Req) ->
    try cowboy_req:parse_header(<<"authorization">>, Req) of
        {bearer, T} -> T;
        _           -> undefined
    catch _:_ -> undefined
    end.

cookie_token(Req) ->
    try proplists:get_value(?COOKIE, cowboy_req:parse_cookies(Req))
    catch _:_ -> undefined
    end.

query_token(Req) ->
    try proplists:get_value(<<"token">>, cowboy_req:parse_qs(Req))
    catch _:_ -> undefined
    end.

%% Constant-time comparison once the lengths match.
valid(Presented, Token) when is_binary(Presented),
                             byte_size(Presented) =:= byte_size(Token) ->
    crypto:hash_equals(Presented, Token);
valid(_, _) ->
    false.

is_websocket(Req) ->
    case cowboy_req:header(<<"upgrade">>, Req) of
        undefined -> false;
        Upgrade   -> string:lowercase(Upgrade) =:= <<"websocket">>
    end.

wants_html(Req) ->
    case cowboy_req:header(<<"accept">>, Req) of
        undefined -> false;
        Accept    -> binary:match(Accept, <<"text/html">>) =/= nomatch
    end.

configured_token() ->
    case os:getenv("AGENTS_API_TOKEN") of
        Env when is_list(Env), Env =/= "" ->
            list_to_binary(Env);
        _ ->
            case application:get_env(web, api_token) of
                {ok, T} when is_binary(T), T =/= <<>> -> T;
                {ok, T} when is_list(T), T =/= ""     -> list_to_binary(T);
                _                                      -> undefined
            end
    end.
