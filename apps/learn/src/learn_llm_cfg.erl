%% learn_llm_cfg.erl — Centralised LLM endpoint configuration
%%
%% Priority order (highest to lowest):
%%   1. persistent_term set by learn_engine:init/1 (from #engine_config{})
%%   2. OS environment variables  AGENTLEARN_LLM_BASE_URL, AGENTLEARN_LLM_API_KEY,
%%      AGENTLEARN_LLM_MODEL first, then VLLM_BASE_URL, VLLM_API_KEY, LLM_MODEL, …
%%      The AGENTLEARN_LLM_* ones let agentlearn's own calls (analysis, judging)
%%      reach the model directly (in FVLLMP: vllm-proxy) while the agents, in
%%      the same node, go through VLLM_* (pearl, with their instance's token).
%%   3. Application env  (sys.config)
%%   4. Built-in defaults  (localhost:8000, no key)
%%
%% All other modules read from here — no module hard-codes a URL.

-module(learn_llm_cfg).

-export([
    set/1,
    chat_url/0,
    api_key/0,
    model/0,
    embedding_url/0,
    embedding_model/0,
    embeddings_enabled/0,
    get_all/0
]).

-define(PTERM_KEY, learn_llm_cfg).

%% ---------------------------------------------------------------------------
%% set/1  — called by learn_engine:init/1 from #engine_config{} fields.
%% ---------------------------------------------------------------------------
-spec set(map()) -> ok.
set(Cfg) ->
    Merged = maps:merge(from_env(), Cfg),   %% explicit Cfg wins over env
    persistent_term:put(?PTERM_KEY, Merged),
    logger:info("[learn_llm_cfg] chat=~s  embed=~s  embeddings=~p  model=~s",
                [maps:get(chat_url,         Merged),
                 maps:get(embedding_url,    Merged),
                 maps:get(embeddings_enabled, Merged),
                 maps:get(model,            Merged)]),
    ok.

%% ---------------------------------------------------------------------------
%% Accessors — cheap persistent_term reads on the hot path
%% ---------------------------------------------------------------------------
-spec chat_url()          -> binary() | undefined.
-spec api_key()           -> binary().
-spec model()             -> binary().
-spec embedding_url()     -> binary().
-spec embedding_model()   -> binary().
-spec embeddings_enabled()-> boolean().

chat_url()           -> maps:get(chat_url,          get_all()).
api_key()            -> maps:get(api_key,            get_all()).
model()              -> maps:get(model,              get_all()).
embedding_url()      -> maps:get(embedding_url,      get_all()).
embedding_model()    -> maps:get(embedding_model,    get_all()).
embeddings_enabled() -> maps:get(embeddings_enabled, get_all()).

-spec get_all() -> map().
get_all() ->
    try persistent_term:get(?PTERM_KEY)
    catch error:badarg -> from_env()
    end.

%% ---------------------------------------------------------------------------
%% Build config from OS env + application env (no persistent_term write)
%% ---------------------------------------------------------------------------
from_env() ->
    E = fun(Keys, Default) when is_list(hd(Keys)) ->
                case [list_to_binary(V) || K <- Keys, V <- [os:getenv(K)], V =/= false, V =/= ""] of
                    [First | _] -> First;
                    []          -> Default
                end;
           (Key, Default) ->
                case os:getenv(Key) of
                    V when V =/= false, V =/= "" -> list_to_binary(V);
                    _                            -> Default
                end
    end,
    AppEnv = fun(Key, Default) ->
        application:get_env(learn, Key, Default)
    end,
    %% learn's own AGENTLEARN_* first; then the product's policy
    %% (models:endpoint/2: none leaves chat_url undefined, and learn's model
    %% calls answer no_model), else eAgent's defaults as always
    Chat = case models:endpoint(learn, #{}) of
        {ok, #{base_url := PU, api_key := PK, model := PM}} ->
            #{chat_url => E(["AGENTLEARN_LLM_BASE_URL"], PU), api_key => E(["AGENTLEARN_LLM_API_KEY"], PK),
              model => E(["AGENTLEARN_LLM_MODEL"], PM)};
        {none, _} ->
            #{chat_url => E(["AGENTLEARN_LLM_BASE_URL"], undefined),
              api_key => E(["AGENTLEARN_LLM_API_KEY"], <<"none">>),
              model => E(["AGENTLEARN_LLM_MODEL"], undefined)};
        default ->
            #{chat_url => E(["AGENTLEARN_LLM_BASE_URL", "VLLM_BASE_URL"],
                            to_bin(AppEnv(vllm_base_url, "http://localhost:8000/v1"))),
              api_key => E(["AGENTLEARN_LLM_API_KEY", "VLLM_API_KEY"],
                           to_bin(AppEnv(vllm_api_key, "none"))),
              model => E(["AGENTLEARN_LLM_MODEL", "LLM_MODEL"],
                         to_bin(AppEnv(llm_model, "meta-llama/Llama-3.1-8B-Instruct")))}
    end,
    Chat#{
        embedding_url     => E("EMBEDDING_BASE_URL",
                               to_bin(AppEnv(embedding_base_url, "http://localhost:8001/v1"))),
        embedding_model   => E("EMBEDDING_MODEL",
                               to_bin(AppEnv(embedding_model, "text-embedding-3-small"))),
        embeddings_enabled=> AppEnv(embeddings_enabled, true)
    }.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L)   -> list_to_binary(L);
to_bin(A) when is_atom(A)   -> atom_to_binary(A, utf8).
