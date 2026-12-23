%%% openai_chat_concurrency_test.erl — model calls run side by side (up to
%%% MODEL_MAX_CONCURRENT), not one after another through one process.
-module(openai_chat_concurrency_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2]).   %% the fake model server

-define(L, openai_chat_concurrency_test_llm).
-define(DELAY, 400).

concurrency_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     [{timeout, 30, fun side_by_side/0}, {timeout, 30, fun queued_beyond_the_limit/0},
      {timeout, 30, fun busy_is_tried_again/0}, {timeout, 30, fun busy_falls_back/0}]}.

setup() ->
    {ok, _} = application:ensure_all_started(cowboy),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile(
                                     [{'_', [{"/v1/chat/completions", ?MODULE, []}]}])}}),
    os:putenv("VLLM_BASE_URL", "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ "/v1"),
    ok.

cleanup(_) ->
    cowboy:stop_listener(?L),
    os:unsetenv("VLLM_BASE_URL"),
    os:unsetenv("MODEL_MAX_CONCURRENT").

init(Req0, State) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    %% "busy N" in the request: answer 503 to the first N calls of that model
    case re:run(Body, "\"model\":\"busy-([0-9]+)\"", [{capture, [1], list}]) of
        {match, [N]} ->
            C = ets:update_counter(busy_calls, n, 1, {n, 0}),
            case C =< list_to_integer(N) of
                true -> {ok, cowboy_req:reply(503, #{}, <<"{\"error\":{\"message\":\"scheduler queue full\"}}">>, Req1), State};
                false -> answer(Req1, State)
            end;
        nomatch ->
            case re:run(Body, "\"model\":\"(refuse|small)\"", [{capture, [1], binary}]) of
                {match, [<<"refuse">>]} ->
                    {ok, cowboy_req:reply(400, #{}, <<"{\"error\":{\"message\":\"bad request\"}}">>, Req1), State};
                {match, [<<"small">>]} ->
                    ets:update_counter(busy_calls, small, 1, {small, 0}),
                    answer(Req1, State);
                nomatch ->
                    timer:sleep(?DELAY),
                    answer(Req1, State)
            end
    end.

answer(Req1, State) ->
    Resp = #{<<"choices">> => [#{<<"message">> => #{<<"role">> => <<"assistant">>, <<"content">> => <<"ok">>}}]},
    {ok, cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Resp), Req1), State}.

%% a busy server (503) gets the call again; past the retries, the error
busy_is_tried_again() ->
    os:putenv("MODEL_RETRY_DELAYS_MS", "50,50"),
    ets:new(busy_calls, [named_table, public]),
    Msgs = [#{<<"role">> => <<"user">>, <<"content">> => <<"q">>}],
    try
        with_client(fun() ->
            ?assertMatch({ok, _}, openai_chat:create_chat_completion(<<"busy-2">>, Msgs, #{})),
            ets:insert(busy_calls, {n, 0}),
            ?assertMatch({error, {api_error, 503, _}}, openai_chat:create_chat_completion(<<"busy-3">>, Msgs, #{}))
        end)
    after
        ets:delete(busy_calls), os:unsetenv("MODEL_RETRY_DELAYS_MS")
    end.

%% the main model stays busy: the smaller one answers, and says so; a
%% refusal is not sent to it; fallback_only goes straight to it
busy_falls_back() ->
    os:putenv("MODEL_RETRY_DELAYS_MS", "20"),
    os:putenv("EAGENT_FALLBACK_URL", os:getenv("VLLM_BASE_URL")),
    os:putenv("EAGENT_FALLBACK_MODEL", "small"),
    ets:new(busy_calls, [named_table, public]),
    Msgs = [#{<<"role">> => <<"user">>, <<"content">> => <<"q">>}],
    try
        with_client(fun() ->
            {ok, #{<<"eagent_fallback">> := <<"small">>}} = openai_chat:create_chat_completion(<<"busy-99">>, Msgs, #{}),
            ?assertMatch({error, {api_error, 400, _}}, openai_chat:create_chat_completion(<<"refuse">>, Msgs, #{})),
            ?assertMatch({error, {api_error, 503, _}},
                         openai_chat:create_chat_completion(<<"busy-99">>, Msgs, #{fallback => false})),
            [{small, 1}] = ets:lookup(busy_calls, small),
            {ok, #{<<"eagent_fallback">> := <<"small">>}} =
                openai_chat:create_chat_completion(<<"busy-99">>, Msgs, #{fallback_only => true}),
            [{small, 2}] = ets:lookup(busy_calls, small)
        end),
        %% without a fallback configured: the error as before
        os:unsetenv("EAGENT_FALLBACK_URL"),
        with_client(fun() ->
            ?assertMatch({error, {api_error, 503, _}}, openai_chat:create_chat_completion(<<"busy-99">>, Msgs, #{}))
        end)
    after
        ets:delete(busy_calls),
        [os:unsetenv(V) || V <- ["MODEL_RETRY_DELAYS_MS", "EAGENT_FALLBACK_URL", "EAGENT_FALLBACK_MODEL"]]
    end.

%% four calls take about one call's time
side_by_side() ->
    os:unsetenv("MODEL_MAX_CONCURRENT"),
    Ms = with_client(fun() -> calls(4) end),
    ?assert(Ms < 3 * ?DELAY).

%% with a limit of 1 they wait for each other
queued_beyond_the_limit() ->
    os:putenv("MODEL_MAX_CONCURRENT", "1"),
    Ms = with_client(fun() -> calls(3) end),
    ?assert(Ms >= 3 * ?DELAY).

with_client(F) ->
    case whereis(openai_chat) of undefined -> ok; Old -> gen_server:stop(Old) end,
    {ok, Pid} = openai_chat:start_link(#{}), unlink(Pid),
    try F() after gen_server:stop(Pid) end.

calls(N) ->
    Self = self(),
    T0 = erlang:monotonic_time(millisecond),
    [spawn(fun() ->
         Self ! {done, openai_chat:create_chat_completion(<<"m">>, [#{<<"role">> => <<"user">>, <<"content">> => <<"q">>}], #{})}
     end) || _ <- lists:seq(1, N)],
    Results = [receive {done, R} -> R after 10_000 -> timeout end || _ <- lists:seq(1, N)],
    [?assertMatch({ok, #{<<"choices">> := _}}, R) || R <- Results],
    erlang:monotonic_time(millisecond) - T0.
