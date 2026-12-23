%%% fake_gitea.erl — Gitea's OAuth endpoints for the sign-in tests: any code
%%% is accepted; the user is the code itself ("code-<login>").
-module(fake_gitea).
-export([start/0, stop/0, url/0, init/2]).

start() ->
    {ok, _} = cowboy:start_clear(?MODULE, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', [{"/login/oauth/[...]", ?MODULE, []}]}])}}),
    ok.
stop() -> cowboy:stop_listener(?MODULE).
url() -> "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?MODULE)).

init(Req0, S) ->
    {Status, Body, Req} = case cowboy_req:path(Req0) of
        <<"/login/oauth/access_token">> ->
            {ok, B, R} = cowboy_req:read_body(Req0),
            Q = uri_string:dissect_query(B),
            case {proplists:get_value(<<"client_secret">>, Q), proplists:get_value(<<"code">>, Q)} of
                {<<"test-secret">>, <<"code-", Login/binary>>} ->
                    {200, json:encode(#{access_token => <<"tok-", Login/binary>>, token_type => <<"bearer">>}), R};
                _ -> {400, <<"{\"error\":\"invalid_grant\"}">>, R}
            end;
        <<"/login/oauth/userinfo">> ->
            case cowboy_req:header(<<"authorization">>, Req0) of
                <<"Bearer tok-", Login/binary>> -> {200, json:encode(#{sub => <<"1">>, preferred_username => Login}), Req0};
                _ -> {401, <<"{}">>, Req0}
            end
    end,
    {ok, cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, Body, Req), S}.
