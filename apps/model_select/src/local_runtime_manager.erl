%% local_runtime_manager.erl
%%
%% Manages connections to every supported local inference runtime.
%% Supported runtimes (all expose OpenAI-compatible /v1/chat/completions):
%%
%%   ollama      - http://localhost:11434/v1
%%   llama_cpp   - http://localhost:8080/v1
%%   vllm        - http://localhost:8001/v1   (or VLLM_BASE_URL env var)
%%   lm_studio   - http://localhost:1234/v1
%%   localai     - http://localhost:8080/v1  (same port as llama_cpp by default)
%%   jan         - http://localhost:1337/v1
%%
%% Every runtime is health-checked every ?HEALTH_INTERVAL_MS.
%% Callers ask for the best live endpoint for a given model id.
-module(local_runtime_manager).
-behaviour(gen_server).

-export([start_link/0]).
-export([
    available_runtimes/0,
    get_endpoint/1,
    get_any_endpoint/0,
    is_runtime_alive/1,
    pull_model/2,
    list_running_models/1,
    add_runtime/2,
    set_runtime_url/2
]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-include_lib("agents/include/agent_logging.hrl").

-define(SERVER,              ?MODULE).
-define(HEALTH_INTERVAL_MS,  30_000).
-define(HTTP_TIMEOUT_MS,      5_000).

-record(runtime_info, {
    id          :: atom(),
    base_url    :: string(),
    api_key     :: string(),      %% "ollama" / "" for local runtimes
    alive       = false :: boolean(),
    models      = []    :: [binary()],
    last_check  = 0     :: integer()
}).

-record(state, {
    runtimes = #{} :: #{atom() => #runtime_info{}}
}).

%%=============================================================================
%% Public API
%%=============================================================================

start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

%% Return all runtimes that are currently responding.
-spec available_runtimes() -> [atom()].
available_runtimes() ->
    gen_server:call(?SERVER, available_runtimes).

%% Return {ok, #{base_url, api_key}} for the runtime best suited to run ModelId.
%% Prefers Ollama (auto-pull); falls back through other live runtimes.
-spec get_endpoint(binary()) -> {ok, map()} | {error, no_runtime}.
get_endpoint(ModelId) ->
    gen_server:call(?SERVER, {get_endpoint, ModelId}).

%% Return any live runtime endpoint (useful for embeddings).
-spec get_any_endpoint() -> {ok, map()} | {error, no_runtime}.
get_any_endpoint() ->
    gen_server:call(?SERVER, get_any_endpoint).

-spec is_runtime_alive(atom()) -> boolean().
is_runtime_alive(RuntimeId) ->
    gen_server:call(?SERVER, {is_alive, RuntimeId}).

%% Ask Ollama to pull a model (non-blocking: Ollama streams pull progress).
-spec pull_model(atom(), binary()) -> ok | {error, term()}.
pull_model(RuntimeId, ModelId) ->
    gen_server:cast(?SERVER, {pull_model, RuntimeId, ModelId}).

%% Ask a runtime for its currently loaded model list.
-spec list_running_models(atom()) -> {ok, [binary()]} | {error, term()}.
list_running_models(RuntimeId) ->
    gen_server:call(?SERVER, {list_models, RuntimeId}).

%% Register a runtime with a custom URL (e.g. remote vLLM instance).
-spec add_runtime(atom(), string()) -> ok.
add_runtime(RuntimeId, BaseUrl) ->
    gen_server:call(?SERVER, {add_runtime, RuntimeId, BaseUrl}).

%% Change the URL for an existing runtime (e.g. non-default port).
-spec set_runtime_url(atom(), string()) -> ok | {error, not_found}.
set_runtime_url(RuntimeId, NewUrl) ->
    gen_server:call(?SERVER, {set_runtime_url, RuntimeId, NewUrl}).

%%=============================================================================
%% gen_server
%%=============================================================================

init([]) ->
    application:ensure_all_started(inets),
    application:ensure_all_started(ssl),

    Defaults = default_runtimes(),
    %% Allow sys.config overrides: {local_runtimes, [{ollama, "http://..."}]}
    Configured = application:get_env(agents, local_runtimes, []),
    Runtimes0  = lists:foldl(fun({Id, Url}, Acc) ->
        maps:update_with(Id, fun(R) -> R#runtime_info{base_url = Url} end,
                         #runtime_info{id = Id, base_url = Url,
                                       api_key = default_key(Id)},
                         Acc)
    end, Defaults, Configured),

    %% BUG FIX 1: Override vLLM URL from VLLM_BASE_URL env var.
    %% The Erlang app runs inside Docker; "localhost" is the container, not the
    %% host.  docker-compose sets VLLM_BASE_URL=http://host.docker.internal:8001/v1
    %% so the health-check can actually reach the host-side vLLM process.
    Runtimes = case os:getenv("VLLM_BASE_URL") of
        false -> Runtimes0;
        ""    -> Runtimes0;
        Url   ->
            ?LOG_INFO("[RUNTIME] Overriding vllm base_url from VLLM_BASE_URL: ~s", [Url]),
            maps:update_with(vllm,
                             fun(R) -> R#runtime_info{base_url = Url} end,
                             Runtimes0)
    end,

    erlang:send_after(0, self(), health_check),
    {ok, #state{runtimes = Runtimes}}.

%%-----------------------------------------------------------------------------
handle_call(available_runtimes, _From, #state{runtimes = Rs} = S) ->
    Alive = [Id || {Id, R} <- maps:to_list(Rs), R#runtime_info.alive],
    {reply, Alive, S};

handle_call({get_endpoint, ModelId}, _From, #state{runtimes = Rs} = S) ->
    %% Preference order: ollama (can auto-pull), then any other live runtime
    Ordered = order_runtimes_for_model(ModelId, Rs),
    case lists:search(fun(R) -> R#runtime_info.alive end, Ordered) of
        {value, R} ->
            EP = #{base_url => list_to_binary(R#runtime_info.base_url),
                   api_key  => list_to_binary(R#runtime_info.api_key)},
            {reply, {ok, EP}, S};
        false ->
            {reply, {error, no_runtime}, S}
    end;

handle_call(get_any_endpoint, _From, #state{runtimes = Rs} = S) ->
    case [R || {_, R} <- maps:to_list(Rs), R#runtime_info.alive] of
        [R | _] ->
            EP = #{base_url => list_to_binary(R#runtime_info.base_url),
                   api_key  => list_to_binary(R#runtime_info.api_key)},
            {reply, {ok, EP}, S};
        [] ->
            {reply, {error, no_runtime}, S}
    end;

handle_call({is_alive, Id}, _From, #state{runtimes = Rs} = S) ->
    Alive = case maps:get(Id, Rs, undefined) of
        undefined -> false;
        R         -> R#runtime_info.alive
    end,
    {reply, Alive, S};

handle_call({list_models, RuntimeId}, _From, #state{runtimes = Rs} = S) ->
    case maps:get(RuntimeId, Rs, undefined) of
        undefined ->
            {reply, {error, unknown_runtime}, S};
        R ->
            Result = fetch_model_list(R),
            {reply, Result, S}
    end;

handle_call({add_runtime, Id, Url}, _From, #state{runtimes = Rs} = S) ->
    R    = #runtime_info{id = Id, base_url = Url, api_key = default_key(Id)},
    NewRs = maps:put(Id, R, Rs),
    {reply, ok, S#state{runtimes = NewRs}};

handle_call({set_runtime_url, Id, Url}, _From, #state{runtimes = Rs} = S) ->
    case maps:get(Id, Rs, undefined) of
        undefined -> {reply, {error, not_found}, S};
        R         ->
            NewRs = maps:put(Id, R#runtime_info{base_url = Url}, Rs),
            {reply, ok, S#state{runtimes = NewRs}}
    end;

handle_call(_Req, _From, S) ->
    {reply, {error, unknown}, S}.

%%-----------------------------------------------------------------------------
handle_cast({pull_model, RuntimeId, ModelId}, #state{runtimes = Rs} = S) ->
    case maps:get(RuntimeId, Rs, undefined) of
        undefined -> ok;
        R         -> spawn(fun() -> do_pull_model(R, ModelId) end)
    end,
    {noreply, S};

handle_cast(_Msg, S) -> {noreply, S}.

%%-----------------------------------------------------------------------------
handle_info(health_check, #state{runtimes = Rs} = S) ->
    Updated = maps:map(fun(_Id, R) -> check_health(R) end, Rs),
    %% logged when a runtime came up or went down, not every check
    Alive = fun(M) -> lists:sort([Id || {Id, R} <- maps:to_list(M), R#runtime_info.alive]) end,
    (Alive(Rs) =/= Alive(Updated) orelse get(health_logged) =/= true) andalso
        begin put(health_logged, true), alive_summary(Updated) end,
    erlang:send_after(?HEALTH_INTERVAL_MS, self(), health_check),
    {noreply, S#state{runtimes = Updated}};

handle_info(_Msg, S) -> {noreply, S}.

terminate(_,_) -> ok.
code_change(_,S,_) -> {ok, S}.

%%=============================================================================
%% Private helpers
%%=============================================================================

default_runtimes() ->
    maps:from_list([{Id, #runtime_info{id = Id,
                                       base_url = U,
                                       api_key  = default_key(Id)}}
                    || {Id, U} <- [
        {ollama,    "http://localhost:11434/v1"},
        {llama_cpp, "http://localhost:8080/v1"},
        {vllm,      "http://localhost:8001/v1"},
        {lm_studio, "http://localhost:1234/v1"},
        {localai,   "http://localhost:8085/v1"},  %% avoid port clash with llama_cpp
        {jan,       "http://localhost:1337/v1"}
    ]]).

default_key(ollama)    -> "ollama";
default_key(lm_studio) -> "lm-studio";
default_key(jan)       -> "jan";
default_key(_)         -> "none".

%% Health check: GET /models (OpenAI-compatible models endpoint).
check_health(#runtime_info{base_url = Url} = R) ->
    ModelsUrl = Url ++ "/models",
    Req       = {ModelsUrl, [{"Authorization", "Bearer " ++ R#runtime_info.api_key}]},
    case outbound_policy:request(get, Req,
                       [{timeout, ?HTTP_TIMEOUT_MS}, {connect_timeout, 2000}],
                       [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, Body}} ->
            Models = parse_models(Body),
            R#runtime_info{alive = true, models = Models,
                           last_check = erlang:monotonic_time(millisecond)};
        _ ->
            R#runtime_info{alive = false,
                           last_check = erlang:monotonic_time(millisecond)}
    end.

parse_models(Body) ->
    try
        #{<<"data">> := Data} = jsx:decode(Body, [return_maps]),
        [maps:get(<<"id">>, M, <<>>) || M <- Data]
    catch _:_ -> []
    end.

fetch_model_list(R) ->
    Url = R#runtime_info.base_url ++ "/models",
    Req = {Url, [{"Authorization", "Bearer " ++ R#runtime_info.api_key}]},
    case outbound_policy:request(get, Req,
                       [{timeout, ?HTTP_TIMEOUT_MS}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, Body}} ->
            {ok, parse_models(Body)};
        {ok, {{_, Code, _}, _, _}} ->
            {error, {http_error, Code}};
        {error, Reason} ->
            {error, Reason}
    end.

%% Ollama can auto-pull missing models; prefer it first.
order_runtimes_for_model(ModelId, Rs) ->
    All = maps:values(Rs),
    %% Runtimes that already have the model loaded go first
    {Has, NoModel} = lists:partition(
        fun(R) -> lists:member(ModelId, R#runtime_info.models) end, All),
    %% Among the rest, prefer ollama (it can pull on demand)
    {HasOllama, Rest} = lists:partition(
        fun(R) -> R#runtime_info.id =:= ollama end, NoModel),
    Has ++ HasOllama ++ Rest.

do_pull_model(#runtime_info{id = ollama, base_url = Url, api_key = Key},
              ModelId) ->
    %% POST /api/pull  (Ollama-native endpoint, not /v1)
    OllamaBase = re:replace(Url, "/v1$", "", [{return, list}]),
    PullUrl    = OllamaBase ++ "/api/pull",
    Body       = jsx:encode(#{<<"name">> => ModelId, <<"stream">> => false}),
    Req        = {PullUrl,
                  [{"Authorization", "Bearer " ++ Key},
                   {"Content-Type",  "application/json"}],
                  "application/json", Body},
    ?LOG_INFO("[RUNTIME] Pulling model ~p from Ollama...", [ModelId]),
    case outbound_policy:request(post, Req, [{timeout, 600_000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, _}} ->
            ?LOG_SUCCESS("[RUNTIME] Model ~p pulled successfully", [ModelId]);
        Other ->
            ?LOG_ERROR("[RUNTIME] Pull failed for ~p: ~p", [ModelId, Other])
    end;
do_pull_model(R, ModelId) ->
    ?LOG_WARNING("[RUNTIME] Pull not supported for ~p, skipping ~p",
                 [R#runtime_info.id, ModelId]).

alive_summary(Rs) ->
    Alive = [atom_to_list(Id) || {Id, R} <- maps:to_list(Rs), R#runtime_info.alive],
    Dead  = [atom_to_list(Id) || {Id, R} <- maps:to_list(Rs), not R#runtime_info.alive],
    ?LOG_INFO("[RUNTIME] Health: alive=~s  dead=~s",
              [string:join(Alive, ","), string:join(Dead, ",")]).
