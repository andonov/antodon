%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_model.erl — the one model endpoint, if there is one: Antodon's
%% model policy for eAgent (models / endpoint_policy = {antodon_model,
%% endpoint}, config/sys.config). eAgent asks models:endpoint/2 before every
%% model call (an agent, a chat, embeddings, learning); Antodon answers the
%% same endpoint for every purpose, or none.
%%
%% A model is optional (spec G3, A3): without one, detection, learned
%% procedures and template explanations still work; with one, agents also
%% reason (deep path), chat and write analyses.
%%
%% Settings, environment first (antodon.conf), then the models app env:
%%   ANTODON_MODEL_URL  model_url  base URL of an OpenAI-compatible API,
%%                                 e.g. http://127.0.0.1:11434/v1 (Ollama)
%%   ANTODON_MODEL      model      model name; "none" switches the model off
%%   ANTODON_MODEL_KEY  model_key  API key, if the server wants one
%% eagent's names still work as aliases: VLLM_BASE_URL, LLM_MODEL,
%% VLLM_API_KEY.
%%
%% No URL means no model. In local-only mode (outbound_policy, the default)
%% a URL that is not loopback or private also means no model, and says why.
-module(antodon_model).

-export([endpoint/0, endpoint/2, configured/0, describe/0]).

-define(DEFAULT_MODEL, <<"default">>).

-type endpoint() :: #{base_url := binary(), api_key := binary(), model := binary()}.
-export_type([endpoint/0]).

%% eAgent's policy callback (models:endpoint/2): one endpoint for chat,
%% embeddings and learning alike.
-spec endpoint(chat | embeddings | learn, map()) -> {ok, endpoint()} | {none, binary()}.
endpoint(_Purpose, _Context) -> endpoint().

%% The endpoint to call, or why there is none.
-spec endpoint() -> {ok, endpoint()} | {none, binary()}.
endpoint() ->
    Model = setting(["ANTODON_MODEL", "LLM_MODEL"], model),
    Url = setting(["ANTODON_MODEL_URL", "VLLM_BASE_URL"], model_url),
    case {Model, Url} of
        {<<"none">>, _} ->
            {none, <<"switched off (ANTODON_MODEL=none)">>};
        {_, undefined} ->
            {none, <<"not configured (ANTODON_MODEL_URL)">>};
        {_, U} ->
            case outbound_policy:check_url(U) of
                ok ->
                    {ok, #{base_url => string:trim(U, trailing, "/"),
                           api_key => default(setting(["ANTODON_MODEL_KEY", "VLLM_API_KEY"], model_key),
                                              <<"none">>),
                           model => default(Model, ?DEFAULT_MODEL)}};
                {error, Why} ->
                    {none, iolist_to_binary(io_lib:format("refused by the local-only policy: ~0p", [Why]))}
            end
    end.

-spec configured() -> boolean().
configured() ->
    element(1, endpoint()) =:= ok.

%% For health and the UI: never includes the key.
-spec describe() -> map().
describe() ->
    case endpoint() of
        {ok, #{base_url := U, model := M}} -> #{configured => true, base_url => U, model => M};
        {none, Why} -> #{configured => false, reason => Why}
    end.

%% -- Internal -----------------------------------------------------------------

setting(EnvVars, AppKey) ->
    case [V || K <- EnvVars, V <- [os:getenv(K)], V =/= false, V =/= ""] of
        [V | _] -> unicode:characters_to_binary(V);
        [] ->
            case application:get_env(models, AppKey) of
                {ok, V} when is_binary(V), V =/= <<>> -> V;
                {ok, V} when is_list(V), V =/= "" -> unicode:characters_to_binary(V);
                _ -> undefined
            end
    end.

default(undefined, D) -> D;
default(V, _) -> V.
