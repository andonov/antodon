%% eagent_home_handler.erl — / opens EAGENT_HOME (e.g. /public/chat/assistant,
%% the chat of the one-command setup), else the eagent dashboard (/eagents).
-module(eagent_home_handler).
-export([init/2]).

init(Req0, State) ->
    Home = case os:getenv("EAGENT_HOME") of
        "/" ++ _ = H -> list_to_binary(H);
        _ -> <<"/eagents">>
    end,
    {ok, cowboy_req:reply(302, #{<<"location">> => Home}, Req0), State}.
