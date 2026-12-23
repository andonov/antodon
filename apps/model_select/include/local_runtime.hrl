%% local_runtime.hrl
%% Shared record definitions used by local_model_registry, hardware_detector,
%% and model_selection_strategy.

-ifndef(LOCAL_RUNTIME_HRL).
-define(LOCAL_RUNTIME_HRL, true).

-record(model_def, {
    id             :: binary(),
    display_name   :: binary(),
    tier           :: 1 | 2,
    params_b       :: float(),
    vram_mb_q4     :: integer(),
    capabilities   :: [atom()],
    context_k      :: integer(),
    tool_calling   :: boolean(),
    streaming      :: boolean(),
    ollama_id      :: binary(),
    runtime_hint   :: ollama | llama_cpp | vllm | any,
    description    :: binary()
}).

-record(hw, {
    vram_mb   :: integer() | unknown,
    ram_mb    :: integer() | unknown,
    cpu_cores :: integer(),
    gpu_name  :: binary() | none,
    has_gpu   :: boolean(),
    probed_at :: integer()
}).

-type model_def() :: #model_def{}.
-type task_type() :: code | reasoning | math | chat | embeddings | fast | general.

-endif.
