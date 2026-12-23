%% openai_chat.erl
%% OpenAI Chat Completions API client
-module(openai_chat).
-behaviour(gen_server).

%% API exports
-export([
    start_link/1,
    create_chat_completion/3,
    create_streaming_completion/3,
    create_completion/2,
    stream_chat/3,
    chat_completion/1
]).
-ifdef(TEST).
-export([sanitize_for_json/1]).
-endif.

%% gen_server callbacks
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-define(SERVER, ?MODULE).
%% The caller waits longer than one request may take (request_timeout/0), so
%% a slow model ends as {request_failed, timeout} here, and the fallback gets
%% its turn, instead of the caller giving up first.
-define(DEFAULT_TIMEOUT, 180000).

%% Logging macros
-include_lib("kernel/include/logger.hrl").
-define(LOG_SUCCESS(Msg), ?LOG_INFO(Msg)).
-define(LOG_SUCCESS(Msg, Args), ?LOG_INFO(Msg, Args)).

-record(state, {
    api_key  = undefined :: binary() | undefined,
    base_url = undefined :: binary() | undefined,   %% resolved at init from env
    rate_limiter = undefined :: pid() | undefined,
    options = #{} :: map(),
    %% model calls run in workers, at most max_running at a time; the rest
    %% wait in order (MODEL_MAX_CONCURRENT, default 8)
    running = #{} :: #{reference() => gen_server:from()},
    waiting = queue:new() :: queue:queue(),
    max_running = 8 :: pos_integer()
}).

%% Public API

%% Start the chat client
start_link(Options) ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, Options, []).

%% Create a chat completion
create_chat_completion(Model, Messages, Options) ->
    Timeout = maps:get(timeout, Options, ?DEFAULT_TIMEOUT),
    openai_call:call(?SERVER, {create_chat_completion, Model, Messages, Options}, Timeout).

%% Create a streaming chat completion
create_streaming_completion(Model, Messages, Options) ->
    Timeout = maps:get(timeout, Options, ?DEFAULT_TIMEOUT),
    openai_call:call(?SERVER, {create_streaming_completion, Model, Messages, Options}, Timeout).

%% gen_server callbacks

init(Options) ->
    % Ensure inets application is started for httpc
    case application:ensure_all_started(inets) of
        {ok, _} -> ok;
        {error, _} = Error -> error(Error)
    end,
    
    %% Base URL: VLLM_BASE_URL → https://openrouter.ai/api/v1
    %% Direct OpenAI/Anthropic endpoints are intentionally not used here;
    %% cloud routing goes through OpenRouter.
    %% Without VLLM_BASE_URL: in local-only mode the same local default as
    %% llm_selector's local tier (Ollama's port); otherwise OpenRouter.
    BaseUrl = case os:getenv("VLLM_BASE_URL") of
        V when V =/= false, V =/= "" -> list_to_binary(V);
        _ ->
            case outbound_policy:local_only() of
                true  -> <<"http://localhost:11434/v1">>;
                false -> <<"https://openrouter.ai/api/v1">>
            end
    end,

    %% API key: VLLM_API_KEY → OPENROUTER_API_KEY → <<"none">>
    %% vLLM started without --api-key accepts any non-empty token.
    %% The literal <<"none">> works for vLLM instances with no auth configured.
    ApiKey = case os:getenv("VLLM_API_KEY") of
        K when K =/= false, K =/= "" -> list_to_binary(K);
        _ ->
            case os:getenv("OPENROUTER_API_KEY") of
                R when R =/= false, R =/= "" -> list_to_binary(R);
                _                            -> <<"none">>
            end
    end,
    
    % Set up rate limiter
    RateLimiter = case whereis(openai_rate_limiter) of
        undefined -> undefined;
        Pid -> Pid
    end,
    
    {ok, #state{
        api_key      = ApiKey,
        base_url     = BaseUrl,
        rate_limiter = RateLimiter,
        options      = Options,
        max_running  = max_running()
    }}.

max_running() ->
    case catch list_to_integer(os:getenv("MODEL_MAX_CONCURRENT", "8")) of
        N when is_integer(N), N >= 1 -> N;
        _ -> 8
    end.

%% Each completion runs in its own worker, so one slow model call does not
%% hold up the others (this process only hands them out).
handle_call({create_chat_completion, _, _, _} = Call, From, State) ->
    {noreply, start_or_wait({Call, From}, State)};

handle_call({create_streaming_completion, Model, Messages, Options}, {From, _}, State) ->
    ?LOG_DEBUG("[CHAT_API]  Starting streaming completion"),
    ?LOG_DEBUG("[CHAT_API] Model: ~p", [Model]),
    ?LOG_DEBUG("[CHAT_API] Messages: ~p", [length(Messages)]),
    ?LOG_DEBUG("[CHAT_API] Stream options: ~p", [Options]),
    
    spawn(fun() -> 
        ?LOG_DEBUG("[CHAT_API] Spawned streaming worker for ~p", [From]),
        do_create_streaming_completion(Model, Messages, Options#{stream => true}, From, State) 
    end),
    {reply, ok, State};

handle_call(_Request, _From, State) ->
    {reply, {error, not_implemented}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({'DOWN', Ref, process, _, Reason}, #state{running = Running} = State)
  when is_map_key(Ref, Running) ->
    %% a worker that crashed has not answered its caller
    Reason =:= normal orelse
        gen_server:reply(maps:get(Ref, Running), {error, {model_call_crashed, Reason}}),
    {noreply, next(State#state{running = maps:remove(Ref, Running)})};
handle_info(_Info, State) ->
    {noreply, State}.

start_or_wait(Job, #state{running = R, max_running = Max, waiting = W} = State) ->
    case map_size(R) < Max of
        true  -> start(Job, State);
        false -> State#state{waiting = queue:in(Job, W)}
    end.

next(#state{waiting = W} = State) ->
    case queue:out(W) of
        {{value, Job}, W1} -> start_or_wait(Job, State#state{waiting = W1});
        {empty, _}         -> State
    end.

start({{create_chat_completion, Model, Messages, Options}, From}, #state{running = R} = State) ->
    {_, Ref} = spawn_monitor(fun() ->
        gen_server:reply(From, completion(Model, Messages, Options, State))
    end),
    State#state{running = R#{Ref => From}}.

completion(Model, Messages, Options, State) ->
    ?LOG_DEBUG("[CHAT_API] Chat completion request: model ~p, ~p messages", [Model, length(Messages)]),
    StartTime = erlang:monotonic_time(millisecond),
    Primary = fun() -> with_retries(fun() -> do_create_chat_completion(Model, Messages, Options, State) end,
                                    retry_delays()) end,
    case with_fallback(Primary, Messages, Options, State) of
        {ok, Response} ->
            Duration = erlang:monotonic_time(millisecond) - StartTime,
            Usage = maps:get(<<"usage">>, Response, #{}),
            TotalTokens = maps:get(<<"total_tokens">>, Usage, 0),
            ?LOG_SUCCESS("[CHAT_API]  Completion successful in ~pms (tokens: ~p)", [Duration, TotalTokens]),
            model_call(ok, Duration),
            {ok, Response};
        {error, Reason} ->
            Duration = erlang:monotonic_time(millisecond) - StartTime,
            ?LOG_ERROR("[CHAT_API]  Completion failed after ~pms: ~p", [Duration, Reason]),
            model_call(error, Duration),
            {error, Reason}
    end.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%% Internal functions

%% the product's policy may say there is no model: nothing is sent
do_create_chat_completion(Model, Messages, Options, State) ->
    try do_create_chat_completion1(Model, Messages, Options, State)
    catch throw:{no_model, Why} -> {error, {no_model, Why}}
    end.

do_create_chat_completion1(Model, Messages, Options, #state{api_key = ApiKey, base_url = BaseUrl}) ->
    ?LOG_DEBUG("[CHAT_API] Building request for model: ~p", [Model]),
    %% Per-request overrides let the model selector switch runtimes dynamically.
    %% the caller's endpoint (an agent passes its own), else the product's
    %% policy (models:endpoint/2: none sends nothing), else this server's own
    {EffBaseUrl, EffApiKey} = endpoint(Options, BaseUrl, ApiKey),
    Url = <<EffBaseUrl/binary, "/chat/completions">>,
    
    % Calculate message tokens estimate
    MessageSizeEstimate = lists:foldl(fun(Msg, Acc) ->
        %% content may be null (a message with tool calls) or a list of parts
        Acc + case maps:get(<<"content">>, Msg, <<>>) of
            B when is_binary(B) -> byte_size(B) div 4;   % Rough token estimate
            _ -> 0
        end
    end, 0, Messages),
    ?LOG_DEBUG("[CHAT_API] Estimated input tokens: ~p", [MessageSizeEstimate]),
    
    % Build request body
    Body = #{
        <<"model">> => Model,
        <<"messages">> => Messages
    },
    
    % Add optional parameters based on model type
    IsOSeries = is_o_series_model(Model),
    
    Body1 = case {maps:get(temperature, Options, undefined), IsOSeries} of
        {undefined, _} -> Body;
        {_, true} -> Body; % O-series models don't support temperature
        {Temp, false} -> Body#{<<"temperature">> => Temp}
    end,
    
    Body2 = case {maps:get(max_tokens, Options, undefined), maps:get(max_completion_tokens, Options, undefined), IsOSeries} of
        %% Always send a max_tokens value — omitting it makes some providers
        %% treat output budget as 0 and immediately reject the request.
        {undefined, undefined, true}  -> Body1#{<<"max_completion_tokens">> => 8192};
        {undefined, undefined, false} -> Body1#{<<"max_tokens">>            => 8192};
        {_, undefined, true}  -> Body1; % O-series: max_tokens not supported
        {MaxTokens, undefined, false} -> Body1#{<<"max_tokens">> => MaxTokens};
        {_, MaxCompletionTokens, true}  -> Body1#{<<"max_completion_tokens">> => MaxCompletionTokens};
        {_, MaxCompletionTokens, false} -> Body1#{<<"max_completion_tokens">> => MaxCompletionTokens}
    end,
    
    % Add reasoning_effort for o-series models
    Body2_5 = case {maps:get(reasoning_effort, Options, undefined), IsOSeries} of
        {undefined, _} -> Body2;
        {_, false} -> Body2; % Non-o-series models don't support reasoning_effort
        {ReasoningEffort, true} -> Body2#{<<"reasoning_effort">> => ReasoningEffort}
    end,
    
    Body3 = case maps:get(stream, Options, undefined) of
        undefined -> Body2_5;
        Stream -> Body2_5#{<<"stream">> => Stream}
    end,
    %% No tools: send neither "tools" nor "tool_choice" (an empty list would
    %% leave sanitize_for_json as "" and the server refuses it).
    Body4 = case maps:get(tools, Options, undefined) of
        undefined -> Body3;
        []        -> Body3;
        Tools -> Body3#{<<"tools">> => Tools}
    end,
    Body5 = case {maps:get(tool_choice, Options, undefined), maps:is_key(<<"tools">>, Body4)} of
        {undefined, _} -> Body4;
        {_, false}     -> Body4;
        {ToolChoice, true} -> Body4#{<<"tool_choice">> => ToolChoice}
    end,
    %% A structured answer: the server constrains the output to the schema
    %% (an instance's output_schema, agent_instance).
    Body5b = case maps:get(response_format, Options, undefined) of
        undefined -> Body5;
        RF -> Body5#{<<"response_format">> => RF}
    end,
    
    % Sanitize and encode body to JSON
    SanitizedBody = sanitize_for_json(Body5b),
    JsonBody = try jsx:encode(SanitizedBody) of
        EncodedJson -> EncodedJson
    catch
        error:badarg ->
            ?LOG_ERROR("[CHAT_API]  JSON encoding failed. Original Body5: ~p, Sanitized: ~p", [Body5, SanitizedBody]),
            error({json_encoding_failed, Body5, SanitizedBody})
    end,
    ?LOG_DEBUG("[CHAT_API] Request body size: ~p bytes", [byte_size(JsonBody)]),
    
    % Log if tools are being used
    case maps:get(<<"tools">>, Body5, undefined) of
        undefined -> ok;
        ToolsList -> ?LOG_DEBUG("[CHAT_API]  Using ~p tools", [length(ToolsList)])
    end,
    
    % Build headers
    Headers = [
        {"Authorization", "Bearer " ++ binary_to_list(EffApiKey)},
        {"Content-Type", "application/json"}
    ],
    
    ?LOG_DEBUG("[CHAT_API]  Sending request to ~p", [EffBaseUrl]),
    RequestStartTime = erlang:monotonic_time(millisecond),
    
    % Make HTTP request
    case outbound_policy:request(post, {binary_to_list(Url), Headers, "application/json", JsonBody}, 
                      [{timeout, request_timeout()}, {connect_timeout, 5000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, ResponseBody}} ->
            RequestDuration = erlang:monotonic_time(millisecond) - RequestStartTime,
            ?LOG_DEBUG("[CHAT_API]  Response received in ~pms", [RequestDuration]),
            ?LOG_DEBUG("[CHAT_API] Response size: ~p bytes", [byte_size(ResponseBody)]),
            
            case jsx:decode(ResponseBody, [return_maps]) of
                Response when is_map(Response) ->
                    % Log usage stats
                    case maps:get(<<"usage">>, Response, undefined) of
                        undefined -> ok;
                        Usage ->
                            ?LOG_DEBUG("[CHAT_API]  Token usage - Prompt: ~p, Completion: ~p, Total: ~p",
                                    [maps:get(<<"prompt_tokens">>, Usage, 0),
                                     maps:get(<<"completion_tokens">>, Usage, 0),
                                     maps:get(<<"total_tokens">>, Usage, 0)])
                    end,
                    
                    % Check for function calls
                    case maps:get(<<"choices">>, Response, []) of
                        [#{<<"message">> := #{<<"tool_calls">> := ToolCalls}} | _] when is_list(ToolCalls) ->
                            ?LOG_DEBUG("[CHAT_API]  Response contains ~p tool calls", [length(ToolCalls)]);
                        _ -> ok
                    end,
                    
                    {ok, Response};
                _ ->
                    ?LOG_ERROR("[CHAT_API] Invalid response format"),
                    {error, invalid_response}
            end;
        {ok, {{_, StatusCode, _}, _, ResponseBody}} ->
            RequestDuration = erlang:monotonic_time(millisecond) - RequestStartTime,
            ?LOG_ERROR("[CHAT_API]  API error after ~pms - Status: ~p", [RequestDuration, StatusCode]),
            
            % Try to parse error response
            case catch jsx:decode(ResponseBody, [return_maps]) of
                #{<<"error">> := Error} when not is_map(Error) ->
                    %% Some servers (pearl among them) send the error as text.
                    ?LOG_ERROR("[CHAT_API] Error: ~p", [Error]),
                    {error, {api_error, StatusCode, #{<<"message">> => Error}}};
                #{<<"error">> := Error} ->
                    ErrorMsg = maps:get(<<"message">>, Error, <<"Unknown error">>),
                    ErrorType = maps:get(<<"type">>, Error, <<"unknown">>),
                    ?LOG_ERROR("[CHAT_API] Error details - Type: ~s, Message: ~s", [ErrorType, ErrorMsg]),
                    {error, {api_error, StatusCode, Error}};
                _ ->
                    ?LOG_ERROR("[CHAT_API] Raw error response: ~s", [ResponseBody]),
                    {error, {http_error, StatusCode, ResponseBody}}
            end;
        {error, Reason} ->
            RequestDuration = erlang:monotonic_time(millisecond) - RequestStartTime,
            ?LOG_ERROR("[CHAT_API]  Request failed after ~pms: ~p", [RequestDuration, Reason]),
            {error, {request_failed, Reason}}
    end.

%% Streaming implementation
do_create_streaming_completion(Model, Messages, Options, CallerPid, State) ->
    try do_create_streaming_completion1(Model, Messages, Options, CallerPid, State)
    catch throw:{no_model, Why} ->
        %% told the way every stream error is
        CallerPid ! {stream_error, {no_model, Why}},
        {error, {no_model, Why}}
    end.

do_create_streaming_completion1(Model, Messages, Options, CallerPid, #state{api_key = ApiKey, base_url = BaseUrl}) ->
    ?LOG_DEBUG("[CHAT_STREAM]  Starting streaming request for ~p", [CallerPid]),
    %% the caller's endpoint (an agent passes its own), else the product's
    %% policy (models:endpoint/2: none sends nothing), else this server's own
    {EffBaseUrl, EffApiKey} = endpoint(Options, BaseUrl, ApiKey),
    Url = <<EffBaseUrl/binary, "/chat/completions">>,
    
    % Build request body with stream enabled
    Body = #{
        <<"model">> => Model,
        <<"messages">> => Messages,
        <<"stream">> => true
    },
    
    % Add optional parameters based on model type
    IsOSeries = is_o_series_model(Model),
    
    Body1 = case {maps:get(temperature, Options, undefined), IsOSeries} of
        {undefined, _} -> Body;
        {_, true} -> Body; % O-series models don't support temperature
        {Temp, false} -> Body#{<<"temperature">> => Temp}
    end,
    
    Body2 = case {maps:get(max_tokens, Options, undefined), maps:get(max_completion_tokens, Options, undefined), IsOSeries} of
        {undefined, undefined, true}  -> Body1#{<<"max_completion_tokens">> => 8192};
        {undefined, undefined, false} -> Body1#{<<"max_tokens">>            => 8192};
        {_, undefined, true} -> Body1; % O-series models don't support max_tokens, only max_completion_tokens
        {MaxTokens, undefined, false} -> Body1#{<<"max_tokens">> => MaxTokens};
        {_, MaxCompletionTokens, true} -> Body1#{<<"max_completion_tokens">> => MaxCompletionTokens};
        {_, MaxCompletionTokens, false} -> Body1#{<<"max_completion_tokens">> => MaxCompletionTokens} % Prefer max_completion_tokens if both provided
    end,
    
    % Add reasoning_effort for o-series models
    Body2_5 = case {maps:get(reasoning_effort, Options, undefined), IsOSeries} of
        {undefined, _} -> Body2;
        {_, false} -> Body2; % Non-o-series models don't support reasoning_effort
        {ReasoningEffort, true} -> Body2#{<<"reasoning_effort">> => ReasoningEffort}
    end,
    
    Body3 = case maps:get(tools, Options, undefined) of
        undefined -> Body2_5;
        []        -> Body2_5;
        Tools -> Body2_5#{<<"tools">> => Tools}
    end,
    Body4 = case {maps:get(tool_choice, Options, undefined), maps:is_key(<<"tools">>, Body3)} of
        {undefined, _} -> Body3;
        {_, false}     -> Body3;
        {ToolChoice, true} -> Body3#{<<"tool_choice">> => ToolChoice}
    end,
    
    % Sanitize and encode body to JSON
    SanitizedBody = sanitize_for_json(Body4),
    
    % CRITICAL FIX: Deduplicate messages to prevent JSON encoding failures
    DeduplicatedBody = case SanitizedBody of
        #{<<"messages">> := MsgList} when is_list(MsgList) ->
            UniqueMessages = deduplicate_messages(MsgList),
            ?LOG_DEBUG("[CHAT_STREAM]  Deduplicated ~p messages to ~p", [length(MsgList), length(UniqueMessages)]),
            SanitizedBody#{<<"messages">> => UniqueMessages};
        _ -> SanitizedBody
    end,
    
    JsonBody = try jsx:encode(DeduplicatedBody) of
        EncodedJson -> EncodedJson
    catch
        error:badarg ->
            ?LOG_ERROR("[CHAT_STREAM]  JSON encoding failed. Original Body4: ~p, Sanitized: ~p, Deduplicated: ~p", [Body4, SanitizedBody, DeduplicatedBody]),
            error({json_encoding_failed, Body4, SanitizedBody, DeduplicatedBody})
    end,
    ?LOG_DEBUG("[CHAT_STREAM] Request body size: ~p bytes", [byte_size(JsonBody)]),
    
    % Build headers
    Headers = [
        {"Authorization", "Bearer " ++ binary_to_list(EffApiKey)},
        {"Content-Type", "application/json"}
    ],
    
    ?LOG_INFO("[CHAT_STREAM]  Initiating SSE to ~p", [EffBaseUrl]),
    
    % Make HTTP request with streaming
    case outbound_policy:request(post, {binary_to_list(Url), Headers, "application/json", JsonBody},
                      [{timeout, 60000}, {connect_timeout, 5000}], 
                      [{sync, false}, {stream, self}, {body_format, binary}]) of
        {ok, RequestId} ->
            handle_stream_response(RequestId, CallerPid, <<>>);
        {error, Reason} ->
            gen_server:reply(CallerPid, {error, {request_failed, Reason}})
    end.

handle_stream_response(RequestId, CallerPid, Buffer) ->
    receive
        {http, {RequestId, stream_start, _Headers}} ->
            handle_stream_response(RequestId, CallerPid, Buffer);
            
        {http, {RequestId, stream, BinBodyPart}} ->
            % Accumulate data and process complete events
            NewBuffer = <<Buffer/binary, BinBodyPart/binary>>,
            {ProcessedBuffer, Events} = process_sse_events(NewBuffer),
            
            % Send events to caller
            lists:foreach(fun(Event) ->
                CallerPid ! {stream_chunk, Event}
            end, Events),
            
            % Continue streaming
            handle_stream_response(RequestId, CallerPid, ProcessedBuffer);
            
        {http, {RequestId, stream_end, _Headers}} ->
            % Process any remaining data in buffer
            {_, Events} = process_sse_events(<<Buffer/binary, "\n\n">>),
            lists:foreach(fun(Event) ->
                CallerPid ! {stream_chunk, Event}
            end, Events),
            CallerPid ! stream_complete;
            
        {http, {RequestId, {error, Reason}}} ->
            CallerPid ! {stream_error, Reason}
            
    after 30000 ->
        CallerPid ! {stream_error, timeout}
    end.

%% Process Server-Sent Events (SSE) format with semantic event support
process_sse_events(Buffer) ->
    Lines = binary:split(Buffer, <<"\n">>, [global]),
    process_sse_lines(Lines, [], []).

process_sse_lines([], Acc, Events) ->
    {iolist_to_binary(lists:reverse(Acc)), lists:reverse(Events)};
process_sse_lines([Line | Rest], Acc, Events) ->
    case Line of
        <<"data: ", Data/binary>> ->
            case Data of
                <<"[DONE]">> ->
                    % Stream is complete
                    process_sse_lines(Rest, [], [{stream_done, #{}} | Events]);
                _ ->
                    % Try to parse JSON
                    case catch jsx:decode(Data, [return_maps]) of
                        {'EXIT', _} ->
                            % Incomplete JSON, keep accumulating
                            process_sse_lines(Rest, [Line, <<"\n">> | Acc], Events);
                        Decoded ->
                            % Process semantic events for Responses API or legacy Chat API
                            Event = process_streaming_event(Decoded),
                            process_sse_lines(Rest, [], [Event | Events])
                    end
            end;
        <<>> ->
            % Empty line, potential event boundary
            process_sse_lines(Rest, Acc, Events);
        _ ->
            % Other lines, keep accumulating
            process_sse_lines(Rest, [Line, <<"\n">> | Acc], Events)
    end.

%% Process streaming events for both Responses API and Chat API
process_streaming_event(#{<<"type">> := Type} = Event) ->
    % Responses API semantic events
    case Type of
        <<"response.created">> ->
            #{type => response_created, data => Event};
        <<"response.in_progress">> ->
            #{type => response_in_progress, data => Event};
        <<"response.completed">> ->
            #{type => response_completed, data => Event};
        <<"response.failed">> ->
            #{type => response_failed, data => Event};
        <<"response.output_item.added">> ->
            #{type => output_item_added, data => Event};
        <<"response.output_item.done">> ->
            #{type => output_item_done, data => Event};
        <<"response.content_part.added">> ->
            #{type => content_part_added, data => Event};
        <<"response.content_part.done">> ->
            #{type => content_part_done, data => Event};
        <<"response.output_text.delta">> ->
            Delta = maps:get(<<"delta">>, Event, <<>>),
            #{type => text_delta, data => Delta};
        <<"response.output_text.done">> ->
            #{type => text_done, data => Event};
        <<"response.refusal.delta">> ->
            Delta = maps:get(<<"delta">>, Event, <<>>),
            #{type => refusal_delta, data => Delta};
        <<"response.refusal.done">> ->
            #{type => refusal_done, data => Event};
        <<"response.function_call_arguments.delta">> ->
            Delta = maps:get(<<"delta">>, Event, <<>>),
            #{type => function_call_arguments_delta, data => Delta};
        <<"response.function_call_arguments.done">> ->
            #{type => function_call_arguments_done, data => Event};
        <<"response.file_search_call.in_progress">> ->
            #{type => file_search_in_progress, data => Event};
        <<"response.file_search_call.searching">> ->
            #{type => file_search_searching, data => Event};
        <<"response.file_search_call.completed">> ->
            #{type => file_search_completed, data => Event};
        <<"response.code_interpreter_call.in_progress">> ->
            #{type => code_interpreter_in_progress, data => Event};
        <<"response.code_interpreter_call.code.delta">> ->
            Delta = maps:get(<<"delta">>, Event, <<>>),
            #{type => code_interpreter_code_delta, data => Delta};
        <<"response.code_interpreter_call.code.done">> ->
            #{type => code_interpreter_code_done, data => Event};
        <<"response.code_interpreter_call.interpreting">> ->
            #{type => code_interpreter_interpreting, data => Event};
        <<"response.code_interpreter_call.completed">> ->
            #{type => code_interpreter_completed, data => Event};
        <<"error">> ->
            #{type => error, data => Event};
        _ ->
            #{type => unknown_event, data => Event}
    end;
process_streaming_event(Data) ->
    % Legacy Chat API format - extract content from choices/delta
    extract_stream_content(Data).

extract_stream_content(Data) ->
    case maps:get(<<"choices">>, Data, []) of
        [] -> #{type => content, data => <<>>};
        [Choice | _] ->
            Delta = maps:get(<<"delta">>, Choice, #{}),
            Index = maps:get(<<"index">>, Choice, 0),
            
            % Check for different types of delta content
            case Delta of
                #{<<"content">> := Content} when Content =/= null -> 
                    #{type => content, data => Content};
                #{<<"tool_calls">> := ToolCalls} when ToolCalls =/= null ->
                    % Enhanced tool call handling with index tracking
                    #{type => tool_calls, data => ToolCalls, index => Index};
                #{<<"function_call">> := FuncCall} when FuncCall =/= null ->
                    % Legacy function call format
                    #{type => function_call, data => FuncCall, index => Index};
                #{<<"role">> := Role} ->
                    % Role assignment (usually at the beginning)
                    #{type => role, data => Role};
                _ -> 
                    % Check if this is a finish reason
                    case maps:get(<<"finish_reason">>, Choice, null) of
                        null -> #{type => content, data => <<>>};
                        <<"tool_calls">> -> #{type => finish, reason => tool_calls};
                        Reason -> #{type => finish, reason => Reason}
                    end
            end
    end.

%% A busy model server (429, 502, 503, 504: e.g. vLLM's scheduler queue
%% full, the router restarting) gets the call again after a pause; other
%% errors return at once. Delays: MODEL_RETRY_DELAYS_MS ("2000,5000,10000").
with_retries(Call, Delays) ->
    case {Call(), Delays} of
        {{error, {api_error, Status, _}}, [D | Rest]} when Status =:= 429; Status =:= 502;
                                                         Status =:= 503; Status =:= 504 ->
            ?LOG_WARNING("[CHAT_API] model server busy (~p), again in ~p ms", [Status, D]),
            catch eagent_metrics:inc(eagent_model_retries_total, [{status, Status}]),
            timer:sleep(D),
            with_retries(Call, Rest);
        {Result, _} ->
            Result
    end.

retry_delays() ->
    try [list_to_integer(string:trim(D)) || D <- string:split(os:getenv("MODEL_RETRY_DELAYS_MS", "2000,5000,10000"), ",", all),
                                           string:trim(D) =/= ""]
    catch _:_ -> [2000, 5000, 10000]
    end.

%% The smaller model (EAGENT_FALLBACK_URL, EAGENT_FALLBACK_MODEL; the stack's
%% eagent-fallback on the CPU) when the main one stays busy through the
%% retries or cannot be reached: a busy or unreachable server, not a refusal
%% (a 400 is not fixed by a smaller model). Options fallback => false: never;
%% fallback_only => true: straight to it (the rest of a conversation that
%% already fell back). Its answers carry <<"eagent_fallback">> => Model.
with_fallback(Primary, Messages, Options, State) ->
    Fb = fallback(),
    case {Fb, maps:get(fallback, Options, true), maps:get(fallback_only, Options, false)} of
        {{Url, M}, true, true} -> fallback_call(Url, M, Messages, Options, State);
        {{Url, M}, true, false} ->
            case Primary() of
                {error, Why} = Err ->
                    case busy(Why) of
                        true ->
                            ?LOG_WARNING("[CHAT_API] main model unavailable (~0P); answering with ~s", [Why, 6, M]),
                            case fallback_call(Url, M, Messages, Options, State) of
                                {ok, _} = Ok -> Ok;
                                _ -> Err
                            end;
                        false -> Err
                    end;
                Ok -> Ok
            end;
        _ -> Primary()
    end.

fallback_call(Url, M, Messages, Options, State) ->
    Opts = maps:without([fallback_only], Options#{base_url => Url, api_key => <<"none">>}),
    catch eagent_metrics:inc(eagent_model_fallbacks_total, []),
    case do_create_chat_completion(M, Messages, Opts, State) of
        {ok, R} -> {ok, R#{<<"eagent_fallback">> => M}};
        Err -> Err
    end.

busy({api_error, S, _}) -> lists:member(S, [429, 502, 503, 504]);
busy({http_error, S, _}) -> lists:member(S, [429, 502, 503, 504]);
busy({request_failed, _}) -> true;
busy(_) -> false.

fallback() ->
    case {os:getenv("EAGENT_FALLBACK_URL", ""), os:getenv("EAGENT_FALLBACK_MODEL", "")} of
        {U, M} when U =/= "", M =/= "" -> {list_to_binary(U), list_to_binary(M)};
        _ -> undefined
    end.

%% How long one request to the model may take (MODEL_REQUEST_TIMEOUT_MS,
%% 120 s; a deep answer through a busy vLLM can take a minute or more).
request_timeout() ->
    case catch list_to_integer(os:getenv("MODEL_REQUEST_TIMEOUT_MS", "120000")) of
        N when is_integer(N), N >= 1000 -> N;
        _ -> 120000
    end.

%% A model call in eagent's metrics (agents app; dropped when it is not there).
model_call(Result, Ms) ->
    catch eagent_metrics:inc(eagent_model_calls_total, [{result, Result}]),
    catch eagent_metrics:observe(eagent_model_call_duration_seconds, [], Ms / 1000),
    ok.

%% Helper function to sanitize values for JSON encoding
sanitize_for_json(undefined) -> null;
sanitize_for_json(Value) when is_atom(Value) ->
    case Value of
        true -> true;
        false -> false;
        null -> null;
        _ -> erlang:atom_to_binary(Value, utf8)
    end;
sanitize_for_json(Value) when is_list(Value) ->
    %% Only a character list (Erlang string) becomes a JSON string. A list of
    %% binaries is valid chardata too, and was joined into one string: every
    %% schema's "required" and "enum" lists, in tool definitions and in
    %% response_format, went out as "ab" instead of ["a", "b"] ("Grammar error:
    %% enum must be an array", 2026-11-22).
    case Value =/= [] andalso io_lib:printable_unicode_list(Value) of
        true -> unicode:characters_to_binary(Value);
        false -> [sanitize_for_json(Item) || Item <- Value]
    end;
sanitize_for_json(Value) when is_map(Value) ->
    % Filter out undefined values and sanitize the rest
    FilteredMap = maps:filter(fun(_, V) -> V =/= undefined end, Value),
    maps:map(fun(_, V) -> sanitize_for_json(V) end, FilteredMap);
sanitize_for_json(Value) when is_tuple(Value) ->
    list_to_tuple([sanitize_for_json(Item) || Item <- tuple_to_list(Value)]);
sanitize_for_json(Value) -> Value.

%% Deduplicate messages to prevent JSON encoding failures from circular refs
deduplicate_messages(Messages) when is_list(Messages) ->
    % Create a hash-based deduplication using content and role
    UniqueMessages = lists:foldl(fun(Msg, Acc) ->
        case Msg of
            #{<<"role">> := Role, <<"content">> := Content} ->
                % Create a simple hash key from role and content
                Key = {Role, Content},
                case lists:keyfind(Key, 1, Acc) of
                    false -> [{Key, Msg} | Acc];
                    _ -> Acc % Skip duplicate
                end;
            _ -> 
                % For messages without standard structure, include them
                [{erlang:phash2(Msg), Msg} | Acc]
        end
    end, [], Messages),
    
    % Extract just the messages, preserving order
    [Msg || {_, Msg} <- lists:reverse(UniqueMessages)];
deduplicate_messages(Messages) -> Messages.

%% Helper function to detect models with parameter restrictions
is_o_series_model(Model) when is_binary(Model) ->
    ModelStr = binary_to_list(Model),
    lists:any(fun(Pattern) -> 
        string:str(ModelStr, Pattern) > 0 
    end, ["o1", "o3", "o4-mini", "gpt-4.1"]);
is_o_series_model(_) -> false.

%% Legacy API compatibility functions

%% Simple chat completion with default options
chat_completion(Messages) ->
    create_chat_completion(<<"gpt-4o-mini">>, Messages, #{}).

%% Create completion (non-streaming)
create_completion(Model, Messages) ->
    create_chat_completion(Model, Messages, #{}).

%% Stream chat (legacy name for streaming completion)
stream_chat(Model, Messages, Options) ->
    create_streaming_completion(Model, Messages, Options).

endpoint(Options, BaseUrl, ApiKey) ->
    case {maps:get(base_url, Options, undefined), models:endpoint(chat, #{})} of
        {U, _} when is_binary(U) -> {U, maps:get(api_key, Options, ApiKey)};
        {_, {ok, #{base_url := PU, api_key := PK}}} -> {PU, PK};
        {_, {none, Why}} -> throw({no_model, Why});
        {_, default} -> {BaseUrl, maps:get(api_key, Options, ApiKey)}
    end.
