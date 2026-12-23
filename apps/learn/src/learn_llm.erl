%% learn_llm.erl — HTTP client for OpenAI-compatible chat APIs
%%
%% Works with any OpenAI-compatible backend:
%%   • vLLM   (local):  vllm serve <model> --port 8000
%%   • Ollama (local):  ollama serve  (port 11434, /v1/... compat mode)
%%   • OpenAI (remote): set chat_url to https://api.openai.com/v1
%%
%% Endpoint and key are read from learn_llm_cfg at call time —
%% no process restart needed if config changes between calls.

-module(learn_llm).

-export([project_line/0,
    chat/3,
    chat/4,
    parse_json/1,
    estimate_cost/3
]).

-define(TIMEOUT_MS, 120_000).   %% local models can be slower on first token

%% ---------------------------------------------------------------------------
%% chat/3,4
%%
%% Opts (map, all optional):
%%   max_tokens  => pos_integer()   default 2048
%%   temperature => float()         default 0.2
%%   chat_url    => binary()        override endpoint for this call only
%%   api_key     => binary()        override key   for this call only
%% ---------------------------------------------------------------------------

-spec chat(binary(), binary(), binary()) -> {ok, binary()} | {error, term()}.
chat(Model, SystemPrompt, UserMsg) ->
    chat(Model, SystemPrompt, UserMsg, #{}).

-spec chat(binary(), binary(), binary(), map()) -> {ok, binary()} | {error, term()}.
chat(Model, SystemPrompt, UserMsg, Opts) ->
    case maps:get(chat_url, Opts, learn_llm_cfg:chat_url()) of
        BaseUrl when is_binary(BaseUrl) -> chat(Model, SystemPrompt, UserMsg, Opts, BaseUrl);
        %% the product's policy: no model
        _ -> {error, no_model}
    end.

chat(Model, SystemPrompt, UserMsg, Opts, BaseUrl) ->
    ApiKey  = maps:get(api_key,  Opts, learn_llm_cfg:api_key()),
    Url     = binary_to_list(<<BaseUrl/binary, "/chat/completions">>),

    Body = jiffy:encode(#{
        model       => Model,
        max_tokens  => maps:get(max_tokens,  Opts, 2048),
        temperature => maps:get(temperature, Opts, 0.2),
        messages    => [
            #{role => <<"system">>, content => <<(project_line())/binary, SystemPrompt/binary>>},
            #{role => <<"user">>,   content => UserMsg}
        ]
    }),

    Headers = build_headers(ApiKey),

    logger:debug("LLM call: model=~s url=~s", [Model, Url]),

    case learn_utils:check_outbound(Url) of
        {error, _} = Blocked ->
            logger:warning("LLM call blocked by local-only mode: ~p", [Blocked]),
            Blocked;
        ok ->
            post_chat(Url, Headers, Body)
    end.

post_chat(Url, Headers, Body) ->
    case hackney:post(Url, Headers, Body,
                      [with_body, {recv_timeout, ?TIMEOUT_MS}]) of
        {ok, 200, _H, RespBody} ->
            parse_chat_response(RespBody);

        {ok, StatusCode, _H, RespBody} ->
            logger:warning("LLM API ~w: ~s", [StatusCode, truncate(RespBody, 200)]),
            {error, {http_error, StatusCode, RespBody}};

        {error, Reason} ->
            logger:warning("LLM HTTP error: ~p  (is vLLM running at ~s?)",
                          [Reason, Url]),
            {error, Reason}
    end.

%% ---------------------------------------------------------------------------
%% parse_json/1 — extract JSON from messy LLM output
%%
%% Tries in order:
%%   1. Direct parse
%%   2. Strip ```json ... ``` fences
%%   3. Find first {...} block
%%   4. Find first [...] block
%% ---------------------------------------------------------------------------

-spec parse_json(binary()) -> undefined | map() | list().
parse_json(<<>>) -> undefined;
parse_json(Text) ->
    Stripped = string:trim(Text),
    try_parse([
        fun() -> jiffy:decode(Stripped, [return_maps]) end,
        fun() -> extract_fenced(Stripped) end,
        fun() -> extract_block(Stripped, ${, $}) end,
        fun() -> extract_block(Stripped, $[, $]) end
    ]).

%% ---------------------------------------------------------------------------
%% estimate_cost/3
%%
%% Returns 0.0 for local/unknown models — no billing for vLLM.
%% Only estimates costs for known OpenAI model strings.
%% ---------------------------------------------------------------------------

-spec estimate_cost(binary(), non_neg_integer(), non_neg_integer()) -> float().
estimate_cost(Model, InputTokens, OutputTokens) ->
    {InCost, OutCost} = case Model of
        <<"gpt-4o">>      -> {5.0,  15.0};
        <<"gpt-4o-mini">> -> {0.15,  0.6};
        <<"gpt-4-turbo">> -> {10.0, 30.0};
        _                 -> {0.0,   0.0}   %% local model = free
    end,
    (InputTokens * InCost + OutputTokens * OutCost) / 1_000_000.

%% ===========================================================================
%% Internal helpers
%% ===========================================================================

build_headers(<<"EMPTY">>) ->
    [{<<"Content-Type">>, <<"application/json">>}];
build_headers(<<>>) ->
    [{<<"Content-Type">>, <<"application/json">>}];
build_headers(Key) ->
    [{<<"Content-Type">>,  <<"application/json">>},
     {<<"Authorization">>, <<"Bearer ", Key/binary>>}].

parse_chat_response(Body) ->
    case catch jiffy:decode(Body, [return_maps]) of
        #{<<"choices">> := [#{<<"message">> := #{<<"content">> := Text}} | _]} ->
            {ok, Text};
        #{<<"error">> := #{<<"message">> := Msg}} ->
            logger:warning("LLM returned error: ~s", [Msg]),
            {error, {api_error, Msg}};
        Other ->
            logger:warning("Unexpected LLM response: ~p", [Other]),
            {error, unexpected_response}
    end.

try_parse([]) -> undefined;
try_parse([Fn | Rest]) ->
    try
        case Fn() of
            undefined -> try_parse(Rest);
            Result    -> Result
        end
    catch _:_ -> try_parse(Rest)
    end.

extract_fenced(Text) ->
    case re:run(Text, "```(?:json)?\\s*\\n?(.*?)\\n?\\s*```",
                [dotall, {capture, all_but_first, binary}]) of
        {match, [Inner]} -> jiffy:decode(string:trim(Inner), [return_maps]);
        _                -> undefined
    end.

extract_block(Text, Open, Close) ->
    case binary:match(Text, <<Open>>) of
        nomatch    -> undefined;
        {Start, _} ->
            Sub = binary:part(Text, Start, byte_size(Text) - Start),
            scan_block(Sub, Open, Close, 0, 0, Start, Text)
    end.

scan_block(_Sub, _O, _C, _D, Pos, _Off, _Full)
    when Pos < 0 -> undefined;
scan_block(Sub, O, C, Depth, Pos, Off, Full) ->
    case Pos >= byte_size(Sub) of
        true -> undefined;
        false ->
            Ch = binary:at(Sub, Pos),
            D2 = if Ch =:= O -> Depth + 1;
                    Ch =:= C -> Depth - 1;
                    true     -> Depth
                 end,
            if D2 =:= 0 ->
                Chunk = binary:part(Full, Off, Pos + 1),
                jiffy:decode(Chunk, [return_maps]);
            true ->
                scan_block(Sub, O, C, D2, Pos + 1, Off, Full)
            end
    end.

truncate(B, N) when byte_size(B) =< N -> B;
truncate(B, N) -> <<(binary:part(B, 0, N))/binary, "...">>.

%% learn's own project in the FVLLMP stack: with EAGENT_INSTANCES_ROOT set,
%% the system prompt starts with "Working directory: <root>/_learn", as each
%% instance's starts with its own (device_profiles). pearl keys the calls by
%% that line, and a token scoped to the instances' root admits it; without it
%% learn's analyses were refused (403) under a scoped token.
project_line() ->
    Root = case os:getenv("EAGENT_INSTANCES_ROOT") of
               V when is_list(V), V =/= "" -> V;
               _ -> application:get_env(agents, instances_root, undefined)
           end,
    case Root of
        undefined -> <<>>;
        R -> <<"Working directory: ", (string:trim(unicode:characters_to_binary(R), trailing, "/"))/binary,
               "/_learn\n">>
    end.
