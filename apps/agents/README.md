# agents

eAgent's core: the instances (one per device, software component or
person), the 8-phase pipeline, learned procedures, monitoring, owners and
the tools their agents call. Build, run and deploy from the top-level
`README.md`; the HTTP API is `apps/web` (`/api/v1`, described in
`apps/web/priv/openapi.json`).

| Module | What |
|---|---|
| `device_profiles` | instance profiles (one JSON file each), their prompts, starting their agents |
| `agent_instance` | an instance's agent: model, tools, system prompt, one conversation per thread |
| `agent_tools` | the four tools: `knowledge_base_retrieval`, `device_metrics`, `device_api`, `ask_owner` (and MCP tools from `apps/tools`) |
| `device_api_tool` | `device_api`: calls to a target's own API (`api_base_url`); writes wait for approval |
| `eagent_chat`, `eagent_pipeline` | one request through the 8 phases, the same from every caller |
| `fast_path`, `procedure_store` | learned procedures: matching, replay, maturity |
| `eagent_monitor` | proactive checks, alerts and their analyses |
| `eagent_approvals` | what waits for an instance's owner |
| `eagent_owners` | `depends_on` / `consults`, `ask_owner`, the owners map |
| `eagent_stats` | one row per run: the dashboard's figures |
| `device_metrics` | time series per device, kept 7 days |
| `vector_knowledge_store`, `kb_chunker`, `kb_embeddings` | documentation domains on vecstore, local embeddings |
| `llm_selector`, `model_selection_strategy`, `local_model_registry`, `local_runtime_manager`, `hardware_detector` | which model an agent uses (local endpoints only) |
| `secret_redact`, `secret_redact_h` | no configured credential leaves in a response |
| `ets_snapshot` | ETS tables saved to the data volume |
| `agent`, `agent_sup`, `agent_supervisor`, `agent_registry` | the application and its supervisors |

Originally based on [arthurcolle/agents.erl](https://github.com/arthurcolle/agents.erl);
what eAgent does not use has been removed.
