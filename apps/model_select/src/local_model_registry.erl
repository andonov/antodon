%% local_model_registry.erl
%%
%% Static catalog of every supported open-source model.
%% Stores capabilities, VRAM requirements, Ollama pull IDs and runtime hints.
%% No process - purely functional lookups used by model_selection_strategy.
-module(local_model_registry).
-include("local_runtime.hrl").

-export([
    all/0,
    get/1,
    for_task/1,
    fitting_hardware/1,
    fitting_hardware_for_task/2,
    task_types/0,
    runtimes/0
]).

-include_lib("agents/include/agent_logging.hrl").

%%=============================================================================
%% Record & type definitions
%%=============================================================================


-type runtime()   :: ollama | llama_cpp | vllm | lm_studio | localai | jan.

-export_type([model_def/0, task_type/0, runtime/0]).

%%=============================================================================
%% Public API
%%=============================================================================

-spec task_types() -> [task_type()].
task_types() ->
    [code, reasoning, math, chat, embeddings, fast, general].

-spec runtimes() -> [runtime()].
runtimes() ->
    [ollama, llama_cpp, vllm, lm_studio, localai, jan].

%% Return every model in the catalog.
-spec all() -> [model_def()].
all() -> catalog().

%% Return a single model by id, or {error, not_found}.
-spec get(binary()) -> {ok, model_def()} | {error, not_found}.
get(Id) ->
    case lists:keyfind(Id, #model_def.id, catalog()) of
        false -> {error, not_found};
        M     -> {ok, M}
    end.

%% Return all models that support a given task type.
-spec for_task(task_type()) -> [model_def()].
for_task(Task) ->
    [M || M <- catalog(), lists:member(Task, M#model_def.capabilities)].

%% Return models whose Q4 VRAM requirement fits within AvailMb.
%% Pass 0 to get CPU-runnable models only (those with vram_mb_q4 =< 0).
-spec fitting_hardware(integer()) -> [model_def()].
fitting_hardware(AvailMb) ->
    [M || M <- catalog(), M#model_def.vram_mb_q4 =< AvailMb].

%% Intersection: fits hardware AND supports the task.
-spec fitting_hardware_for_task(integer(), task_type()) -> [model_def()].
fitting_hardware_for_task(AvailMb, Task) ->
    [M || M <- fitting_hardware(AvailMb),
          lists:member(Task, M#model_def.capabilities)].

%%=============================================================================
%% Catalog - one entry per model variant
%%=============================================================================

-spec catalog() -> [model_def()].
catalog() -> [

    %% -- Tier 1 -- General purpose ------------------------------------------

    #model_def{
        id           = <<"llama3.3:70b">>,
        display_name = <<"Llama 3.3 70B">>,
        tier         = 1,
        params_b     = 70.0,
        vram_mb_q4   = 40960,
        capabilities = [reasoning, chat, general, math],
        context_k    = 128,
        tool_calling = true,
        streaming    = true,
        ollama_id    = <<"llama3.3:70b">>,
        runtime_hint = any,
        description  = <<"Meta Llama 3.3 70B - best open general model; near GPT-4o on many benchmarks">>
    },

    #model_def{
        id           = <<"llama3.2:11b">>,
        display_name = <<"Llama 3.2 11B">>,
        tier         = 1,
        params_b     = 11.0,
        vram_mb_q4   = 7168,
        capabilities = [chat, general, fast],
        context_k    = 128,
        tool_calling = true,
        streaming    = true,
        ollama_id    = <<"llama3.2:11b">>,
        runtime_hint = any,
        description  = <<"Meta Llama 3.2 11B - fast, solid tool calling on mid-range hardware">>
    },

    #model_def{
        id           = <<"llama3.2:3b">>,
        display_name = <<"Llama 3.2 3B">>,
        tier         = 1,
        params_b     = 3.0,
        vram_mb_q4   = 2048,
        capabilities = [chat, fast, general],
        context_k    = 128,
        tool_calling = true,
        streaming    = true,
        ollama_id    = <<"llama3.2:3b">>,
        runtime_hint = any,
        description  = <<"Meta Llama 3.2 3B - runs on CPU or 4 GB GPU; fastest option">>
    },

    #model_def{
        id           = <<"qwen2.5:72b">>,
        display_name = <<"Qwen 2.5 72B">>,
        tier         = 1,
        params_b     = 72.0,
        vram_mb_q4   = 40960,
        capabilities = [reasoning, code, math, chat, general],
        context_k    = 128,
        tool_calling = true,
        streaming    = true,
        ollama_id    = <<"qwen2.5:72b">>,
        runtime_hint = any,
        description  = <<"Alibaba Qwen 2.5 72B - excellent multilingual, code and reasoning">>
    },

    #model_def{
        id           = <<"qwen2.5:14b">>,
        display_name = <<"Qwen 2.5 14B">>,
        tier         = 1,
        params_b     = 14.0,
        vram_mb_q4   = 9216,
        capabilities = [reasoning, code, math, chat, general],
        context_k    = 128,
        tool_calling = true,
        streaming    = true,
        ollama_id    = <<"qwen2.5:14b">>,
        runtime_hint = any,
        description  = <<"Qwen 2.5 14B - strong balance of quality and VRAM">>
    },

    #model_def{
        id           = <<"qwen2.5:7b">>,
        display_name = <<"Qwen 2.5 7B">>,
        tier         = 1,
        params_b     = 7.0,
        vram_mb_q4   = 4608,
        capabilities = [code, math, chat, general],
        context_k    = 128,
        tool_calling = true,
        streaming    = true,
        ollama_id    = <<"qwen2.5:7b">>,
        runtime_hint = any,
        description  = <<"Qwen 2.5 7B - great code model for 8 GB GPU">>
    },

    #model_def{
        id           = <<"qwen2.5-coder:32b">>,
        display_name = <<"Qwen 2.5 Coder 32B">>,
        tier         = 1,
        params_b     = 32.0,
        vram_mb_q4   = 20480,
        capabilities = [code, general],
        context_k    = 128,
        tool_calling = true,
        streaming    = true,
        ollama_id    = <<"qwen2.5-coder:32b">>,
        runtime_hint = any,
        description  = <<"Best open coding model at 32B - fill-in-middle, repo-level code">>
    },

    #model_def{
        id           = <<"qwen2.5-coder:7b">>,
        display_name = <<"Qwen 2.5 Coder 7B">>,
        tier         = 1,
        params_b     = 7.0,
        vram_mb_q4   = 4608,
        capabilities = [code, fast],
        context_k    = 128,
        tool_calling = true,
        streaming    = true,
        ollama_id    = <<"qwen2.5-coder:7b">>,
        runtime_hint = any,
        description  = <<"Qwen 2.5 Coder 7B - fast code completion on consumer GPU">>
    },

    #model_def{
        id           = <<"mistral-small3.1:24b">>,
        display_name = <<"Mistral Small 3.1 24B">>,
        tier         = 1,
        params_b     = 24.0,
        vram_mb_q4   = 14336,
        capabilities = [reasoning, chat, general, math],
        context_k    = 128,
        tool_calling = true,
        streaming    = true,
        ollama_id    = <<"mistral-small3.1:24b">>,
        runtime_hint = any,
        description  = <<"Mistral Small 3.1 - strong reasoning, long context (128k), function calling">>
    },

    #model_def{
        id           = <<"gemma3:27b">>,
        display_name = <<"Gemma 3 27B">>,
        tier         = 1,
        params_b     = 27.0,
        vram_mb_q4   = 16384,
        capabilities = [reasoning, chat, general],
        context_k    = 128,
        tool_calling = true,
        streaming    = true,
        ollama_id    = <<"gemma3:27b">>,
        runtime_hint = any,
        description  = <<"Google Gemma 3 27B - fast inference, strong instruction following">>
    },

    #model_def{
        id           = <<"gemma3:12b">>,
        display_name = <<"Gemma 3 12B">>,
        tier         = 1,
        params_b     = 12.0,
        vram_mb_q4   = 7680,
        capabilities = [chat, general, fast],
        context_k    = 128,
        tool_calling = true,
        streaming    = true,
        ollama_id    = <<"gemma3:12b">>,
        runtime_hint = any,
        description  = <<"Google Gemma 3 12B - balanced quality at 8-12 GB VRAM">>
    },

    #model_def{
        id           = <<"gemma3:4b">>,
        display_name = <<"Gemma 3 4B">>,
        tier         = 1,
        params_b     = 4.0,
        vram_mb_q4   = 2560,
        capabilities = [chat, fast, general],
        context_k    = 128,
        tool_calling = false,
        streaming    = true,
        ollama_id    = <<"gemma3:4b">>,
        runtime_hint = any,
        description  = <<"Google Gemma 3 4B - lightweight, CPU-capable">>
    },

    #model_def{
        id           = <<"deepseek-r1:70b">>,
        display_name = <<"DeepSeek-R1 70B">>,
        tier         = 1,
        params_b     = 70.0,
        vram_mb_q4   = 40960,
        capabilities = [reasoning, math, general],
        context_k    = 64,
        tool_calling = false,
        streaming    = true,
        ollama_id    = <<"deepseek-r1:70b">>,
        runtime_hint = any,
        description  = <<"DeepSeek R1 70B - chain-of-thought reasoning, strong math/logic">>
    },

    #model_def{
        id           = <<"deepseek-r1:7b">>,
        display_name = <<"DeepSeek-R1 7B">>,
        tier         = 1,
        params_b     = 7.0,
        vram_mb_q4   = 4608,
        capabilities = [reasoning, math],
        context_k    = 64,
        tool_calling = false,
        streaming    = true,
        ollama_id    = <<"deepseek-r1:7b">>,
        runtime_hint = any,
        description  = <<"DeepSeek R1 7B - compact reasoning model for 8 GB">>
    },

    #model_def{
        id           = <<"phi4:14b">>,
        display_name = <<"Phi-4 14B">>,
        tier         = 1,
        params_b     = 14.0,
        vram_mb_q4   = 9216,
        capabilities = [reasoning, code, math, chat, general],
        context_k    = 16,
        tool_calling = true,
        streaming    = true,
        ollama_id    = <<"phi4:14b">>,
        runtime_hint = any,
        description  = <<"Microsoft Phi-4 14B - punches above its weight on reasoning and code">>
    },

    %% -- Tier 2 -- Specialised -----------------------------------------------

    #model_def{
        id           = <<"codestral:22b">>,
        display_name = <<"Codestral 22B">>,
        tier         = 2,
        params_b     = 22.0,
        vram_mb_q4   = 13312,
        capabilities = [code],
        context_k    = 32,
        tool_calling = false,
        streaming    = true,
        ollama_id    = <<"codestral:22b">>,
        runtime_hint = any,
        description  = <<"Mistral Codestral 22B - code generation and fill-in-the-middle">>
    },

    #model_def{
        id           = <<"starcoder2:15b">>,
        display_name = <<"StarCoder2 15B">>,
        tier         = 2,
        params_b     = 15.0,
        vram_mb_q4   = 9216,
        capabilities = [code],
        context_k    = 16,
        tool_calling = false,
        streaming    = true,
        ollama_id    = <<"starcoder2:15b">>,
        runtime_hint = any,
        description  = <<"StarCoder2 15B - multi-language code, lower VRAM">>
    },

    #model_def{
        id           = <<"starcoder2:7b">>,
        display_name = <<"StarCoder2 7B">>,
        tier         = 2,
        params_b     = 7.0,
        vram_mb_q4   = 4608,
        capabilities = [code, fast],
        context_k    = 16,
        tool_calling = false,
        streaming    = true,
        ollama_id    = <<"starcoder2:7b">>,
        runtime_hint = any,
        description  = <<"StarCoder2 7B - fast code completion at 4-6 GB VRAM">>
    },

    #model_def{
        id           = <<"starcoder2:3b">>,
        display_name = <<"StarCoder2 3B">>,
        tier         = 2,
        params_b     = 3.0,
        vram_mb_q4   = 2048,
        capabilities = [code, fast],
        context_k    = 16,
        tool_calling = false,
        streaming    = true,
        ollama_id    = <<"starcoder2:3b">>,
        runtime_hint = any,
        description  = <<"StarCoder2 3B - CPU-capable code completion">>
    },

    #model_def{
        id           = <<"nous-hermes2:34b">>,
        display_name = <<"Nous Hermes 2 34B">>,
        tier         = 2,
        params_b     = 34.0,
        vram_mb_q4   = 20480,
        capabilities = [reasoning, chat, general],
        context_k    = 32,
        tool_calling = true,
        streaming    = true,
        ollama_id    = <<"nous-hermes2:34b">>,
        runtime_hint = any,
        description  = <<"Nous Hermes 2 34B - strong instruction following for agents">>
    },

    #model_def{
        id           = <<"nous-hermes2:10b">>,
        display_name = <<"Nous Hermes 2 10B">>,
        tier         = 2,
        params_b     = 10.4,
        vram_mb_q4   = 6144,
        capabilities = [chat, general],
        context_k    = 32,
        tool_calling = true,
        streaming    = true,
        ollama_id    = <<"nous-hermes2:10.7b">>,
        runtime_hint = any,
        description  = <<"Nous Hermes 2 10B - solid agent assistant">>
    },

    #model_def{
        id           = <<"openchat:7b">>,
        display_name = <<"OpenChat 3.6 7B">>,
        tier         = 2,
        params_b     = 7.0,
        vram_mb_q4   = 4608,
        capabilities = [chat, fast, general],
        context_k    = 8,
        tool_calling = true,
        streaming    = true,
        ollama_id    = <<"openchat:latest">>,
        runtime_hint = any,
        description  = <<"OpenChat 3.6 7B - fast chat with decent function calling">>
    },

    #model_def{
        id           = <<"dolphin-mixtral:8x7b">>,
        display_name = <<"Dolphin Mixtral 8x7B">>,
        tier         = 2,
        params_b     = 46.7,
        vram_mb_q4   = 28672,
        capabilities = [chat, general, reasoning],
        context_k    = 32,
        tool_calling = false,
        streaming    = true,
        ollama_id    = <<"dolphin-mixtral:8x7b">>,
        runtime_hint = any,
        description  = <<"Dolphin Mixtral 8x7B - uncensored assistant, MoE architecture">>
    },

    %% -- Tier 2 -- Embeddings only -------------------------------------------

    #model_def{
        id           = <<"nomic-embed-text">>,
        display_name = <<"Nomic Embed Text">>,
        tier         = 2,
        params_b     = 0.137,
        vram_mb_q4   = 512,
        capabilities = [embeddings],
        context_k    = 8,
        tool_calling = false,
        streaming    = false,
        ollama_id    = <<"nomic-embed-text">>,
        runtime_hint = ollama,
        description  = <<"Nomic Embed Text - 768-dim embeddings; replaces OpenAI text-embedding-*">>
    },

    #model_def{
        id           = <<"mxbai-embed-large">>,
        display_name = <<"mxbai-embed-large">>,
        tier         = 2,
        params_b     = 0.335,
        vram_mb_q4   = 768,
        capabilities = [embeddings],
        context_k    = 8,
        tool_calling = false,
        streaming    = false,
        ollama_id    = <<"mxbai-embed-large">>,
        runtime_hint = ollama,
        description  = <<"mxbai-embed-large - strong retrieval benchmark scores, 1024-dim">>
    }
].
