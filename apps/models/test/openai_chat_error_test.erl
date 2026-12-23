%%% openai_chat_error_test.erl — a model server's error is an error, not a crash
-module(openai_chat_error_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2]).   %% cowboy handler: a server that refuses every request

-define(L, openai_chat_error_test_listener).

text_error_test_() ->
    {setup,
     fun() ->
         {ok, _} = application:ensure_all_started(cowboy),
         {ok, _} = application:ensure_all_started(models),
         Dispatch = cowboy_router:compile([{'_', [{"/v1/chat/completions", ?MODULE, []}]}]),
         {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                      #{env => #{dispatch => Dispatch}}),
         ok
     end,
     fun(_) -> cowboy:stop_listener(?L), application:stop(models) end,
     [fun text_error_is_returned/0]}.

%% pearl answers some refusals as {"error": "<text>"}: that crashed
%% openai_chat (maps:get on a binary), failing every caller's request.
text_error_is_returned() ->
    Before = whereis(openai_chat),
    Opts = #{base_url => list_to_binary("http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ "/v1"),
             api_key => <<"fvl_0123456789abcdef0123456789abcdef0123456789abcdef">>},
    Result = openai_chat:create_chat_completion(<<"m">>, [#{<<"role">> => <<"user">>, <<"content">> => <<"hi">>}], Opts),
    ?assertMatch({error, {api_error, 400, #{<<"message">> := <<"{http_status,400}">>}}}, Result),
    ?assertEqual(Before, whereis(openai_chat)),
    ?assertEqual(nomatch, binary:match(iolist_to_binary(io_lib:format("~p", [Result])), <<"fvl_">>)).

init(Req0, State) ->
    {ok, cowboy_req:reply(400, #{<<"content-type">> => <<"application/json">>},
                          <<"{\"error\":\"{http_status,400}\"}">>, Req0), State}.
