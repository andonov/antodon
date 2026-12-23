%% models_endpoint_test.erl — the product's model policy (models:endpoint/2):
%% without one every client chooses as before; with one, its endpoint or
%% its "none" holds for every client.
-module(models_endpoint_test).
-include_lib("eunit/include/eunit.hrl").

-export([policy/2]).

%% the test's policy: what the test put in the env
policy(Purpose, Ctx) ->
    {Fun} = persistent_term:get({?MODULE, answer}),
    Fun(Purpose, Ctx).

with_policy(Answer, F) ->
    persistent_term:put({?MODULE, answer}, {Answer}),
    application:set_env(models, endpoint_policy, {?MODULE, policy}),
    try F() after application:unset_env(models, endpoint_policy), persistent_term:erase({?MODULE, answer}) end.

no_policy_is_default_test() ->
    application:unset_env(models, endpoint_policy),
    ?assertEqual(default, models:policy()),
    ?assertEqual(default, models:endpoint(chat, #{})),
    ?assertEqual(#{policy => default}, models:describe()).

policy_endpoint_test() ->
    with_policy(fun(chat, #{instance := <<"p1">>}) -> {ok, #{base_url => <<"http://127.0.0.1:11434/v1">>, model => <<"m">>}};
                   (embeddings, _) -> {ok, #{base_url => <<"http://127.0.0.1:8001/v1">>, api_key => <<"k">>, model => <<"e">>}};
                   (_, _) -> {none, <<"not for this">>} end,
        fun() ->
            %% the key defaults to "none"; the purpose and context reach the policy
            ?assertEqual({ok, #{base_url => <<"http://127.0.0.1:11434/v1">>, model => <<"m">>, api_key => <<"none">>}},
                         models:endpoint(chat, #{instance => <<"p1">>})),
            ?assertMatch({ok, #{api_key := <<"k">>}}, models:endpoint(embeddings, #{})),
            ?assertEqual({none, <<"not for this">>}, models:endpoint(learn, #{}))
        end).

policy_none_and_failure_test() ->
    with_policy(fun(_, _) -> {none, <<"switched off">>} end, fun() ->
        ?assertEqual({none, <<"switched off">>}, models:endpoint(chat, #{})),
        ?assertMatch(#{configured := false, reason := <<"switched off">>}, models:describe())
    end),
    %% a policy that crashes or answers nonsense means no model, never a guess
    with_policy(fun(_, _) -> error(boom) end, fun() ->
        ?assertEqual({none, <<"the model policy failed">>}, models:endpoint(chat, #{}))
    end),
    with_policy(fun(_, _) -> {ok, #{model => <<"m">>}} end, fun() ->
        ?assertEqual({none, <<"the model policy failed">>}, models:endpoint(chat, #{}))
    end).

%% The model client sends nothing when the policy says there is no model.
openai_chat_sends_nothing_test_() ->
    {setup,
     fun() -> {ok, _} = application:ensure_all_started(models), ok end,
     fun(_) -> application:stop(models) end,
     fun(_) -> [fun() ->
         with_policy(fun(_, _) -> {none, <<"no model here">>} end, fun() ->
             ?assertEqual({error, {no_model, <<"no model here">>}},
                          openai_chat:create_chat_completion(<<"m">>, [#{<<"role">> => <<"user">>, <<"content">> => <<"hi">>}], #{}))
         end)
     end] end}.

%% Learning follows the policy too, from its next start (learn_llm_cfg:set/1).
learn_test() ->
    os:unsetenv("AGENTLEARN_LLM_BASE_URL"),
    Cfg = fun() -> ok = learn_llm_cfg:set(#{}), learn_llm_cfg:get_all() end,
    try
        with_policy(fun(_, _) -> {none, <<"none">>} end, fun() ->
            ?assertEqual(undefined, maps:get(chat_url, Cfg())),
            ?assertEqual({error, no_model}, learn_llm:chat(<<"m">>, <<"s">>, <<"u">>, #{}))
        end),
        with_policy(fun(_, _) -> {ok, #{base_url => <<"http://127.0.0.1:11434/v1">>, model => <<"m">>, api_key => <<"k">>}} end,
                    fun() ->
            ?assertMatch(#{chat_url := <<"http://127.0.0.1:11434/v1">>, model := <<"m">>, api_key := <<"k">>}, Cfg())
        end)
    after
        persistent_term:erase(learn_llm_cfg)
    end.
