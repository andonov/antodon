%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_model_test.erl — the one optional model endpoint.
-module(antodon_model_test).
-include_lib("eunit/include/eunit.hrl").

-define(VARS, ["ANTODON_MODEL_URL", "ANTODON_MODEL", "ANTODON_MODEL_KEY",
               "VLLM_BASE_URL", "LLM_MODEL", "VLLM_API_KEY", "AGENTS_LOCAL_ONLY"]).

model_test_() ->
    {foreach, fun clear/0, fun(_) -> clear() end, [
        fun no_url_no_model/0,
        fun switched_off/0,
        fun configured_endpoint/0,
        fun eagent_aliases/0,
        fun antodon_names_win/0,
        fun external_refused_in_local_only/0,
        fun external_allowed_when_local_only_off/0,
        fun app_env/0
    ]}.

no_url_no_model() ->
    ?assertMatch({none, <<"not configured", _/binary>>}, antodon_model:endpoint()),
    ?assertNot(antodon_model:configured()),
    ?assertMatch(#{configured := false, reason := _}, antodon_model:describe()).

switched_off() ->
    os:putenv("ANTODON_MODEL_URL", "http://127.0.0.1:11434/v1"),
    os:putenv("ANTODON_MODEL", "none"),
    ?assertMatch({none, <<"switched off", _/binary>>}, antodon_model:endpoint()).

configured_endpoint() ->
    os:putenv("ANTODON_MODEL_URL", "http://127.0.0.1:11434/v1/"),
    ?assertEqual({ok, #{base_url => <<"http://127.0.0.1:11434/v1">>, api_key => <<"none">>,
                        model => <<"default">>}}, antodon_model:endpoint()),
    os:putenv("ANTODON_MODEL", "qwen2.5:7b"),
    os:putenv("ANTODON_MODEL_KEY", "k"),
    ?assertMatch({ok, #{model := <<"qwen2.5:7b">>, api_key := <<"k">>}}, antodon_model:endpoint()),
    %% the key is never shown
    D = antodon_model:describe(),
    ?assertEqual(#{configured => true, base_url => <<"http://127.0.0.1:11434/v1">>,
                   model => <<"qwen2.5:7b">>}, D).

eagent_aliases() ->
    os:putenv("VLLM_BASE_URL", "http://10.0.0.5:8000/v1"),
    os:putenv("LLM_MODEL", "m1"),
    os:putenv("VLLM_API_KEY", "k1"),
    ?assertEqual({ok, #{base_url => <<"http://10.0.0.5:8000/v1">>, api_key => <<"k1">>, model => <<"m1">>}},
                 antodon_model:endpoint()).

antodon_names_win() ->
    os:putenv("VLLM_BASE_URL", "http://10.0.0.5:8000/v1"),
    os:putenv("ANTODON_MODEL_URL", "http://127.0.0.1:11434/v1"),
    ?assertMatch({ok, #{base_url := <<"http://127.0.0.1:11434/v1">>}}, antodon_model:endpoint()).

external_refused_in_local_only() ->
    os:putenv("ANTODON_MODEL_URL", "https://8.8.8.8/v1"),
    ?assertMatch({none, <<"refused by the local-only policy", _/binary>>}, antodon_model:endpoint()).

external_allowed_when_local_only_off() ->
    os:putenv("ANTODON_MODEL_URL", "https://8.8.8.8/v1"),
    os:putenv("AGENTS_LOCAL_ONLY", "false"),
    ?assertMatch({ok, #{base_url := <<"https://8.8.8.8/v1">>}}, antodon_model:endpoint()).

app_env() ->
    application:set_env(models, model_url, "http://127.0.0.1:8080/v1"),
    application:set_env(models, model, <<"local">>),
    try
        ?assertMatch({ok, #{base_url := <<"http://127.0.0.1:8080/v1">>, model := <<"local">>}},
                     antodon_model:endpoint())
    after
        application:unset_env(models, model_url),
        application:unset_env(models, model)
    end.

clear() ->
    [os:unsetenv(V) || V <- ?VARS],
    ok.
