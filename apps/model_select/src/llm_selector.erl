%%% llm_selector.erl
%%% Central gen_server that owns the active LLM tier selection.
%%%
%%% Three tiers:
%%%   local        - Ollama / llama.cpp / vLLM running on localhost
%%%   remote_free  - OpenRouter free-tier models (no cost, rate-limited)
%%%   remote_paid  - OpenAI / Anthropic (requires paid API key)
%%%
%%% The selector is the single source of truth. Any subsystem that needs
%%% to make an LLM call should ask here first:
%%%
%%%   {ok, #{tier, model, base_url, api_key, headers}} = llm_selector:get_config()
%%%
%%% model_selection_strategy routes new agents through get_config/0 while
%%% the tier is local, and effective_model/1 maps cloud-only model names
%%% (gpt-*, o1/o3/o4*, claude-*) in agent configs to the local model.
%%%
%%% In local-only mode (outbound_policy, on by default) only the local tier
%%% is allowed: remote tiers from LLM_TIER/LLM_PROVIDER are replaced by
%%% local at startup, and set_tier to a remote tier is refused.
%%%
%%% Changing the tier/model is broadcast to:
%%%   - All connected Nova WebSocket clients (via nova_ws_registry)
%%%   - MQTT topic agents-erl/llm/status (if MQTT bridge is running)
-module(llm_selector).
-behaviour(gen_server).

-export([start_link/0]).
-export([
    get_config/0,
    get_tier/0,
    set_tier/1,
    set_tier/2,
    list_models/1,
    available_tiers/0,
    status/0,
    effective_model/1,
    cloud_model_name/1
]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-define(SERVER, ?MODULE).

%% OpenRouter free models - no API key required for basic access,
%% or use OPENROUTER_API_KEY for higher rate limits.
-define(FREE_MODELS, [
    #{id => <<"meta-llama/llama-3.1-8b-instruct:free">>,
      name => <<"Llama 3.1 8B (free)">>,
      context_k => 128, provider => <<"Meta">>},
    #{id => <<"mistralai/mistral-7b-instruct:free">>,
      name => <<"Mistral 7B Instruct (free)">>,
      context_k => 32, provider => <<"Mistral AI">>},
    #{id => <<"google/gemma-2-9b-it:free">>,
      name => <<"Gemma 2 9B IT (free)">>,
      context_k => 8, provider => <<"Google">>},
    #{id => <<"qwen/qwen-2-7b-instruct:free">>,
      name => <<"Qwen 2 7B (free)">>,
      context_k => 128, provider => <<"Alibaba">>},
    #{id => <<"microsoft/phi-3-mini-128k-instruct:free">>,
      name => <<"Phi-3 Mini 128K (free)">>,
      context_k => 128, provider => <<"Microsoft">>},
    #{id => <<"openchat/openchat-7b:free">>,
      name => <<"OpenChat 3.5 7B (free)">>,
      context_k => 8, provider => <<"OpenChat">>}
]).

-define(PAID_MODELS, [
    #{id => <<"gpt-4.1-mini">>,
      name => <<"GPT-4.1 Mini">>,
      context_k => 128, provider => <<"OpenAI">>},
    #{id => <<"gpt-4.1">>,
      name => <<"GPT-4.1">>,
      context_k => 128, provider => <<"OpenAI">>},
    #{id => <<"claude-sonnet-4-20250514">>,
      name => <<"Claude Sonnet 4">>,
      context_k => 200, provider => <<"Anthropic">>},
    #{id => <<"claude-haiku-4-5-20251001">>,
      name => <<"Claude Haiku 4.5">>,
      context_k => 200, provider => <<"Anthropic">>},
    #{id => <<"o4-mini">>,
      name => <<"o4-mini">>,
      context_k => 128, provider => <<"OpenAI">>}
]).

-record(state, {
    tier    :: local | remote_free | remote_paid,
    model   :: binary(),
    history :: [map()]   %% last N selections
}).

%% -- Public API ------------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

%% Returns full config map for the active tier/model.
-spec get_config() -> {ok, map()}.
get_config() ->
    gen_server:call(?SERVER, get_config).

-spec get_tier() -> local | remote_free | remote_paid.
get_tier() ->
    gen_server:call(?SERVER, get_tier).

%% Switch tier; model defaults to the first in that tier's list.
-spec set_tier(local | remote_free | remote_paid) -> ok | {error, term()}.
set_tier(Tier) ->
    DefaultModel = default_model(Tier),
    set_tier(Tier, DefaultModel).

%% Switch tier and select a specific model within it.
-spec set_tier(local | remote_free | remote_paid, binary()) -> ok | {error, term()}.
set_tier(Tier, Model) when is_atom(Tier), is_binary(Model) ->
    gen_server:call(?SERVER, {set_tier, Tier, Model}).

%% List available models for a tier.
-spec list_models(local | remote_free | remote_paid) -> [map()].
list_models(local)       -> list_local_models();
list_models(remote_free) -> ?FREE_MODELS;
list_models(remote_paid) -> ?PAID_MODELS.

-spec available_tiers() -> [map()].
available_tiers() ->
    [
        #{id => <<"local">>,       label => <<"Local">>,
          description => <<"Models running on this machine via Ollama/llama.cpp/vLLM">>,
          requires_key => false},
        #{id => <<"remote_free">>, label => <<"Remote - Free">>,
          description => <<"OpenRouter free-tier models. No cost, rate-limited.">>,
          requires_key => false,
          provider => <<"OpenRouter">>,
          url => <<"https://openrouter.ai">>},
        #{id => <<"remote_paid">>, label => <<"Remote - Paid">>,
          description => <<"OpenAI and Anthropic models. Requires API key.">>,
          requires_key => true,
          providers => [<<"OpenAI">>, <<"Anthropic">>]}
    ].

-spec status() -> map().
status() ->
    gen_server:call(?SERVER, status).

%% -- gen_server ------------------------------------------------------------

init([]) ->
    %% Respect sys.config / env-var defaults
    DefaultTier  = env_tier(),
    DefaultModel = env_model(DefaultTier),
    logger:info("[llm_selector] Starting - tier=~p model=~s",
                [DefaultTier, DefaultModel]),
    {ok, #state{
        tier    = DefaultTier,
        model   = DefaultModel,
        history = []
    }}.

handle_call(get_config, _From, State) ->
    {reply, {ok, build_config(State)}, State};

handle_call(get_tier, _From, #state{tier = T} = State) ->
    {reply, T, State};

handle_call({set_tier, Tier, Model}, _From, State)
  when Tier =/= local ->
    case outbound_policy:local_only() of
        true  -> {reply, {error, {local_only, Tier}}, State};
        false -> handle_set_tier(Tier, Model, State)
    end;
handle_call({set_tier, Tier, Model}, _From, State) ->
    handle_set_tier(Tier, Model, State);

handle_call(get_model, _From, #state{model = M} = State) ->
    {reply, M, State};

handle_call(status, _From, State) ->
    Reply = #{
        tier         => erlang:atom_to_binary(State#state.tier, utf8),
        model        => State#state.model,
        config       => build_config(State),
        history      => State#state.history,
        tiers        => available_tiers()
    },
    {reply, Reply, State};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Msg, State) -> {noreply, State}.
handle_info(_Info, State) -> {noreply, State}.
terminate(_Reason, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% -- Internal -------------------------------------------------------------

handle_set_tier(Tier, Model, State) ->
    case validate_tier(Tier) of
        ok ->
            NewState = State#state{
                tier    = Tier,
                model   = Model,
                history = [#{tier => Tier, model => Model,
                             ts => erlang:system_time(millisecond)}
                           | lists:sublist(State#state.history, 19)]
            },
            logger:info("[llm_selector] Switched to tier=~p model=~s", [Tier, Model]),
            broadcast_change(NewState),
            {reply, ok, NewState};
        {error, _} = Err ->
            {reply, Err, State}
    end.


build_config(#state{tier = local, model = Model}) ->
    BaseUrl = local_base_url(),
    ApiKey  = local_api_key(),
    #{
        tier      => <<"local">>,
        model     => Model,
        base_url  => BaseUrl,
        api_key   => ApiKey,
        headers   => [{<<"authorization">>, <<"Bearer ", ApiKey/binary>>}],
        provider  => <<"vLLM">>
    };

build_config(#state{tier = remote_free, model = Model}) ->
    ApiKey = openrouter_key(),
    #{
        tier      => <<"remote_free">>,
        model     => Model,
        base_url  => <<"https://openrouter.ai/api/v1">>,
        api_key   => ApiKey,
        headers   => openrouter_headers(ApiKey),
        provider  => <<"OpenRouter">>
    };

%% remote_paid now routes through OpenRouter rather than directly to
%% OpenAI / Anthropic.  Set OPENROUTER_API_KEY and pick any model string
%% that OpenRouter exposes (e.g. "openai/gpt-4o", "anthropic/claude-3.5-sonnet").
build_config(#state{tier = remote_paid, model = Model}) ->
    ApiKey = openrouter_key(),
    #{
        tier      => <<"remote_paid">>,
        model     => Model,
        base_url  => <<"https://openrouter.ai/api/v1">>,
        api_key   => ApiKey,
        headers   => openrouter_headers(ApiKey),
        provider  => <<"OpenRouter">>
    }.

%% paid_routing/provider_for_model removed — remote_paid now routes through
%% OpenRouter (see build_config/1).  Set OPENROUTER_API_KEY in .env and use
%% the full OpenRouter model string, e.g. "openai/gpt-4o".

openrouter_headers(ApiKey) ->
    Base = [{<<"http-referer">>, <<"https://github.com/agents-erl">>},
            {<<"x-title">>,     <<"agents-erl">>}],
    case ApiKey of
        <<>> -> Base;
        _      -> [{<<"authorization">>, <<"Bearer ", ApiKey/binary>>} | Base]
    end.

local_base_url() ->
    %% Prefer VLLM_BASE_URL env var; fall back to Ollama-compatible default.
    case os:getenv("VLLM_BASE_URL") of
        V when V =/= false, V =/= "" -> list_to_binary(V);
        _                            -> <<"http://localhost:11434/v1">>
    end.

local_api_key() ->
    case os:getenv("VLLM_API_KEY") of
        K when K =/= false, K =/= "" -> list_to_binary(K);
        _                            -> <<"none">>
    end.

list_local_models() ->
    %% A static list of common local models
    [
        #{id => <<"llama3.2:3b">>,  name => <<"Llama 3.2 3B">>,  context_k => 128},
        #{id => <<"llama3.1:8b">>,  name => <<"Llama 3.1 8B">>,  context_k => 128},
        #{id => <<"mistral:7b">>,   name => <<"Mistral 7B">>,     context_k => 32},
        #{id => <<"qwen2.5:7b">>,   name => <<"Qwen 2.5 7B">>,   context_k => 128},
        #{id => <<"phi3:mini">>,    name => <<"Phi-3 Mini">>,     context_k => 128},
        #{id => <<"gemma2:2b">>,    name => <<"Gemma 2 2B">>,     context_k => 8}
    ].

default_model(local)       -> <<"llama3.2:3b">>;
default_model(remote_free) -> <<"meta-llama/llama-3.1-8b-instruct:free">>;
default_model(remote_paid) -> <<"gpt-4.1-mini">>.

validate_tier(local)       -> ok;
validate_tier(remote_free) -> ok;
validate_tier(remote_paid) -> ok;
validate_tier(Other)       -> {error, {unknown_tier, Other}}.

env_tier() ->
    Tier = env_tier_raw(),
    case Tier =/= local andalso outbound_policy:local_only() of
        true ->
            logger:warning("[llm_selector] tier ~p is not allowed in local-only mode; using local", [Tier]),
            local;
        false ->
            Tier
    end.

env_tier_raw() ->
    %% LLM_TIER takes precedence; fall back to interpreting LLM_PROVIDER.
    case os:getenv("LLM_TIER") of
        false           -> tier_from_provider();
        "local"         -> local;
        "free"          -> remote_free;
        "remote_free"   -> remote_free;
        "paid"          -> remote_paid;
        "remote_paid"   -> remote_paid;
        _               -> tier_from_provider()
    end.

tier_from_provider() ->
    case os:getenv("LLM_PROVIDER") of
        "local_vllm"  -> local;
        "openrouter"  -> remote_free;
        "anthropic"   -> remote_paid;   %% will now go via OpenRouter
        _             -> local           %% safe default: never hit real OpenAI
    end.

env_model(Tier) ->
    case os:getenv("LLM_MODEL") of
        M when is_list(M), M =/= "" -> list_to_binary(M);
        _                           -> default_model(Tier)
    end.

%% The model an agent should use. In the local tier, an unset model or a
%% cloud-only name (a template's gpt-4o, say) becomes the tier's model; any
%% other explicit name wins. Remote tiers keep the requested model.
-spec effective_model(binary() | undefined) -> binary().
effective_model(Requested) ->
    {Tier, TierModel} = try {get_tier(), gen_server:call(?SERVER, get_model)}
                        catch exit:_ -> {env_tier(), env_model(env_tier())}
                        end,
    case {Tier, Requested} of
        {_, undefined} -> TierModel;
        {local, R} ->
            case cloud_model_name(R) of
                true ->
                    logger:info("[llm_selector] local tier: using ~s instead of cloud model ~s",
                                [TierModel, R]),
                    TierModel;
                false -> R
            end;
        {_, R} -> R
    end.

%% Model names only OpenAI / Anthropic serve.
-spec cloud_model_name(binary()) -> boolean().
cloud_model_name(Name) when is_binary(Name) ->
    re:run(Name, <<"^(gpt-|chatgpt-|o[134](-|$)|claude-|text-davinci|davinci|babbage)">>) =/= nomatch;
cloud_model_name(_) ->
    false.

openrouter_key() ->
    env_var(<<"OPENROUTER_API_KEY">>, <<>>).

env_var(Name, Default) ->
    case os:getenv(binary_to_list(Name)) of
        false -> Default;
        Val   -> list_to_binary(Val)
    end.

broadcast_change(#state{tier = Tier, model = Model}) ->
    Msg = #{
        type  => <<"llm_changed">>,
        tier  => erlang:atom_to_binary(Tier, utf8),
        model => Model
    },
    %% Nova WebSocket broadcast
    catch nova_ws_registry:broadcast(Msg),
    %% MQTT
    catch mqtt_agent_bridge:publish_system_event(<<"llm_changed">>, Msg).
