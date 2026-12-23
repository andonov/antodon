%% kb_embeddings.erl
%% Embeddings for the vector knowledge store, from a LOCAL OpenAI-compatible
%% endpoint (vLLM, or the FVLLMP proxy): POST <base_url>/embeddings.
%%
%% Configuration (env var first, then the agents app env):
%%   EMBEDDINGS_BASE_URL  embeddings_base_url  e.g. http://127.0.0.1:8000/v1
%%                                             (falls back to VLLM_BASE_URL)
%%   EMBEDDINGS_MODEL     embeddings_model     model name as the server lists it
%%   EMBEDDINGS_API_KEY   embeddings_api_key   optional Bearer token
%%                                             (falls back to VLLM_API_KEY)
%%
%% Documents must not leave the host's network: in local-only mode (the
%% default, see outbound_policy) the endpoint's host has to resolve only to
%% loopback or private addresses, otherwise every call fails with
%% {error, {non_local_endpoint, Host}}.
-module(kb_embeddings).

-export([embed/1, config/0]).

-define(BATCH, 32).
-define(TIMEOUT_MS, 60_000).

%% Embed a list of texts; vectors come back in input order.
-spec embed([binary()]) -> {ok, [[float()]]} | {error, term()}.
embed([]) ->
    {ok, []};
embed(Texts) ->
    case config() of
        {ok, Cfg} -> embed_batches(Texts, Cfg, []);
        {error, _} = Err -> Err
    end.

-spec config() -> {ok, map()} | {error, term()}.
config() ->
    %% EMBEDDINGS_* first; then the product's policy (models:endpoint/2), else
    %% VLLM_* as always
    {UrlFb, KeyFb} = case models:endpoint(embeddings, #{}) of
        {ok, #{base_url := PU, api_key := PK}} -> {{value, binary_to_list(PU)}, {value, binary_to_list(PK)}};
        {none, _} -> {{value, undefined}, {value, undefined}};
        default -> {"VLLM_BASE_URL", "VLLM_API_KEY"}
    end,
    BaseUrl = setting("EMBEDDINGS_BASE_URL", embeddings_base_url, UrlFb),
    Model   = setting("EMBEDDINGS_MODEL", embeddings_model, undefined),
    ApiKey  = setting("EMBEDDINGS_API_KEY", embeddings_api_key, KeyFb),
    if
        BaseUrl =:= undefined -> {error, {embeddings_not_configured, base_url}};
        Model =:= undefined   -> {error, {embeddings_not_configured, model}};
        true ->
            case outbound_policy:check_url(BaseUrl) of
                ok -> {ok, #{base_url => string:trim(BaseUrl, trailing, "/"),
                             model => Model, api_key => ApiKey}};
                {error, _} = Err -> Err
            end
    end.

%% -- Internal ---------------------------------------------------------------

embed_batches([], _Cfg, Acc) ->
    {ok, lists:append(lists:reverse(Acc))};
embed_batches(Texts, Cfg, Acc) ->
    {Batch, Rest} = lists:split(min(?BATCH, length(Texts)), Texts),
    case request(Batch, Cfg) of
        {ok, Vectors} when length(Vectors) =:= length(Batch) ->
            embed_batches(Rest, Cfg, [Vectors | Acc]);
        {ok, Vectors} ->
            {error, {embedding_count_mismatch, length(Batch), length(Vectors)}};
        {error, _} = Err ->
            Err
    end.

request(Batch, #{base_url := BaseUrl, model := Model, api_key := ApiKey}) ->
    Url = BaseUrl ++ "/embeddings",
    Body = jsx:encode(#{<<"model">> => list_to_binary(Model), <<"input">> => Batch}),
    Headers = case ApiKey of
        undefined -> [];
        Key       -> [{"Authorization", "Bearer " ++ Key}]
    end,
    case outbound_policy:request(post, {Url, Headers, "application/json", Body},
                       [{timeout, ?TIMEOUT_MS}, {connect_timeout, 5000}, {autoredirect, false}],
                       [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, RespBody}} ->
            parse(RespBody);
        {ok, {{_, Status, _}, _, RespBody}} ->
            {error, {embeddings_http_error, Status, truncate(RespBody)}};
        {error, Reason} ->
            {error, {embeddings_unreachable, Reason}}
    end.

%% OpenAI shape: {"data":[{"index":0,"embedding":[...]}, ...]}; sort by index
%% since the spec doesn't promise order.
parse(RespBody) ->
    try jsx:decode(RespBody, [return_maps]) of
        #{<<"data">> := Data} when is_list(Data) ->
            Sorted = lists:keysort(1, [{maps:get(<<"index">>, D, N), maps:get(<<"embedding">>, D)}
                                       || {N, D} <- lists:zip(lists:seq(0, length(Data) - 1), Data)]),
            {ok, [V || {_, V} <- Sorted]};
        Other ->
            {error, {unexpected_embedding_response, truncate(jsx:encode(Other))}}
    catch _:_ ->
        {error, {unexpected_embedding_response, truncate(RespBody)}}
    end.

setting(EnvVar, AppKey, FallbackEnv) ->
    case non_empty(os:getenv(EnvVar)) of
        undefined ->
            case application:get_env(agents, AppKey) of
                {ok, V} when is_binary(V), V =/= <<>> -> binary_to_list(V);
                {ok, V} when is_list(V), V =/= ""     -> V;
                _ when is_tuple(FallbackEnv)         -> element(2, FallbackEnv);
                _ when FallbackEnv =/= undefined     -> non_empty(os:getenv(FallbackEnv));
                _                                     -> undefined
            end;
        V -> V
    end.

non_empty(V) when is_list(V), V =/= "" -> V;
non_empty(_) -> undefined.

truncate(B) when byte_size(B) > 300 -> <<(binary:part(B, 0, 300))/binary, "...">>;
truncate(B) -> B.
