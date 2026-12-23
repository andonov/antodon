%%% kb_embeddings_test.erl — client for a local OpenAI-compatible endpoint
-module(kb_embeddings_test).
-include_lib("eunit/include/eunit.hrl").

with_server_test_() ->
    {setup,
     fun() -> clear(), ok = fake_embeddings_server:start(),
              os:putenv("EMBEDDINGS_BASE_URL", fake_embeddings_server:base_url()),
              os:putenv("EMBEDDINGS_MODEL", "bge-m3") end,
     fun(_) -> fake_embeddings_server:stop(), clear() end,
     [fun vectors_in_input_order/0,
      fun batches_large_input/0,
      fun sends_model_and_key/0,
      fun empty_input/0]}.

vectors_in_input_order() ->
    Texts = [<<"pump pressure">>, <<"firmware reset">>, <<"network error">>],
    ?assertEqual({ok, [fake_embeddings_server:embed(T) || T <- Texts]},
                 kb_embeddings:embed(Texts)).

batches_large_input() ->
    Before = length(fake_embeddings_server:requests()),
    Texts = [integer_to_binary(N) || N <- lists:seq(1, 70)],
    {ok, Vectors} = kb_embeddings:embed(Texts),
    ?assertEqual(70, length(Vectors)),
    New = lists:nthtail(Before, fake_embeddings_server:requests()),
    ?assertEqual([32, 32, 6], lists:sort(fun erlang:'>='/2, [length(I) || #{inputs := I} <- New])).

sends_model_and_key() ->
    os:putenv("EMBEDDINGS_API_KEY", "local-secret"),
    try
        {ok, _} = kb_embeddings:embed([<<"key check">>]),
        [Last] = [R || #{inputs := [<<"key check">>]} = R <- fake_embeddings_server:requests()],
        ?assertEqual(<<"bge-m3">>, maps:get(model, Last)),
        ?assertEqual(<<"Bearer local-secret">>, maps:get(auth, Last))
    after
        os:unsetenv("EMBEDDINGS_API_KEY")
    end.

empty_input() ->
    ?assertEqual({ok, []}, kb_embeddings:embed([])).

%% -- configuration and the local-only rule --------------------------------

config_test_() ->
    {foreach, fun clear/0, fun(_) -> clear() end, [
        fun not_configured/0,
        fun model_required/0,
        fun falls_back_to_vllm_base_url/0,
        fun app_env_config/0,
        fun refuses_public_ip/0,
        fun refuses_public_hostname/0,
        fun local_only_can_be_disabled/0,
        fun accepts_private_ranges/0,
        fun unreachable_is_an_error/0
    ]}.

not_configured() ->
    ?assertEqual({error, {embeddings_not_configured, base_url}}, kb_embeddings:embed([<<"x">>])).

model_required() ->
    os:putenv("EMBEDDINGS_BASE_URL", "http://127.0.0.1:9/v1"),
    ?assertEqual({error, {embeddings_not_configured, model}}, kb_embeddings:config()).

falls_back_to_vllm_base_url() ->
    os:putenv("VLLM_BASE_URL", "http://127.0.0.1:8000/v1/"),
    os:putenv("EMBEDDINGS_MODEL", "m"),
    ?assertMatch({ok, #{base_url := "http://127.0.0.1:8000/v1"}}, kb_embeddings:config()).

app_env_config() ->
    application:set_env(agents, embeddings_base_url, <<"http://localhost:8000/v1">>),
    application:set_env(agents, embeddings_model, <<"bge-m3">>),
    ?assertMatch({ok, #{base_url := "http://localhost:8000/v1", model := "bge-m3"}},
                 kb_embeddings:config()).

refuses_public_ip() ->
    os:putenv("EMBEDDINGS_BASE_URL", "https://8.8.8.8/v1"),
    os:putenv("EMBEDDINGS_MODEL", "m"),
    ?assertEqual({error, {non_local_endpoint, <<"8.8.8.8">>}}, kb_embeddings:embed([<<"secret doc">>])).

local_only_can_be_disabled() ->
    os:putenv("EMBEDDINGS_BASE_URL", "https://8.8.8.8/v1"),
    os:putenv("EMBEDDINGS_MODEL", "m"),
    os:putenv("AGENTS_LOCAL_ONLY", "false"),
    ?assertMatch({ok, _}, kb_embeddings:config()).

refuses_public_hostname() ->
    os:putenv("EMBEDDINGS_BASE_URL", "https://api.openai.com/v1"),
    os:putenv("EMBEDDINGS_MODEL", "m"),
    case kb_embeddings:config() of
        {error, {non_local_endpoint, <<"api.openai.com">>}} -> ok;
        {error, {unresolvable_host, _}} -> ok   %% no DNS here: also refused
    end.

accepts_private_ranges() ->
    os:putenv("EMBEDDINGS_MODEL", "m"),
    [begin
         os:putenv("EMBEDDINGS_BASE_URL", Url),
         ?assertMatch({ok, _}, kb_embeddings:config())
     end || Url <- ["http://127.0.0.1:1/v1", "http://localhost:1/v1", "http://10.0.0.6:8094/v1",
                    "http://172.20.0.5/v1", "http://192.168.1.10/v1", "http://[::1]:8000/v1"]].

unreachable_is_an_error() ->
    os:putenv("EMBEDDINGS_BASE_URL", "http://127.0.0.1:9/v1"),   %% discard port: closed
    os:putenv("EMBEDDINGS_MODEL", "m"),
    {ok, _} = application:ensure_all_started(inets),
    ?assertMatch({error, {embeddings_unreachable, _}}, kb_embeddings:embed([<<"x">>])).

clear() ->
    [os:unsetenv(V) || V <- ["EMBEDDINGS_BASE_URL", "EMBEDDINGS_MODEL", "EMBEDDINGS_API_KEY",
                             "VLLM_BASE_URL", "VLLM_API_KEY", "AGENTS_LOCAL_ONLY"]],
    [application:unset_env(agents, K) || K <- [embeddings_base_url, embeddings_model, embeddings_api_key]],
    ok.
