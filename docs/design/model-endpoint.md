# eAgent: the model as a product's choice — one endpoint, asked in one place

**Status: proposal for discussion, December 2026, from the Antodon team.** It changes no default: a product that
says nothing keeps today's model selection. It is the last of Antodon's patches to eAgent's core.

## 1. What a product like Antodon needs

Antodon protects servers. A model there is optional and, when present, the owner's single choice:

- **No model by default.** Detection, learned and seeded procedures and prepared explanations (the template path,
  #148) work without one. Small servers (1 core, 2 GB) often have none.
- **At most one endpoint,** chosen by the owner: an OpenAI-compatible URL, a model name, a key. No discovery of local
  runtimes, no ranking of models, no cloud fallback.
- **Nothing leaves the host unless the owner says so.** In local-only mode (eAgent's `outbound_policy`) a URL that is
  not loopback or private is refused, and the owner is told why.
- **One answer to "is there a model?"**, everywhere: the instances' agents, chat, the monitor's analyses, embeddings,
  learning. Asked once, not guessed per client.

## 2. What Antodon does today, and why it is a patch

Antodon replaced eAgent's model choice with one module, `antodon_model:endpoint() -> {ok, #{base_url, api_key, model}}
| {none, Why}`, read from the environment (`ANTODON_MODEL_URL`, `ANTODON_MODEL`, `ANTODON_MODEL_KEY`; eAgent's
`VLLM_BASE_URL`, `LLM_MODEL`, `VLLM_API_KEY` as aliases), `none` meaning no model, and local-only enforced. Every
client asks it:

| eAgent module | what it asks |
|---|---|
| `agent_instance` | the endpoint for an instance's agent |
| `eagent_chat` | whether to go deep, or answer `{error, {no_model, Why}}` (the template path) |
| `eagent_monitor` | whether an analysis can ask a model |
| `kb_embeddings`, `learn_llm_cfg`, `learn_profile_runner` | the endpoint for embeddings and learning |
| `openai_chat` | the URL and key of a call |

To make that hold, Antodon removed `llm_selector`, `model_selection_strategy`, `local_model_registry`,
`local_runtime_manager`, `hardware_detector`, `cost_tracker` and `realtime_pricing`: about 2,950 lines it never
runs, and each a source of outbound calls or background work on a protected server.

## 3. The proposal

**One function in the `models` app that every client asks,** and a policy a product may replace:

```erlang
%% models app
-spec models:endpoint(Purpose :: chat | embeddings | learn, Instance :: binary() | undefined) ->
    {ok, #{base_url := binary(), api_key := binary(), model := binary()}} | {none, Why :: binary()}.
```

- **The default policy is today's behaviour:** model selection, local runtimes, the cloud fallback. Nothing changes
  for eAgent's own release.
- **A product replaces it** with the app env `models` / `endpoint_policy`: `{M, F}`, `M:F(Purpose, Instance)`
  answering as above. Antodon's would be `antodon_model:endpoint/2`, one endpoint or none, local-only enforced.
- **`{none, Why}` has one meaning everywhere:** `eagent_chat` answers `{error, {no_model, Why}}` (the template path),
  the monitor writes the prepared explanation, embeddings fall back to words, learning keeps tracing without a model.
- **Model selection, local runtimes and cost tracking become optional,** like the sandbox and NCM in 0.6.0: in their
  own app (`model_select`, say), used by the default policy, left out of `eagent_core`. A product with its own
  policy then carries none of their code or background work.

## 4. What it would take

**Done:** both steps.

- `models:endpoint/2` and the `endpoint_policy` setting; without a policy every client chooses as before (#153).
- The seven call sites above ask it instead of choosing for themselves (#153).
- The selection modules in their own app, `model_select`, out of `eagent_core`'s release: `agent_sup` and
  `openai_sup` no longer start them, `agent_instance` uses them only where they run, and `ci/core_release.sh` checks
  that `eagent_core` has neither the app nor its modules.

Antodon would then drop its model patches and its copy of the deleted modules' absence, and keep only
`antodon_model` as its policy, in its own app. We are glad to write the change once the shape is agreed, as with the
monitor's patches.

## 5. Open questions

1. Is `Purpose` worth having (a product might want a different model for embeddings), or is one endpoint enough?
2. Per instance: does any eAgent user need a model per instance, or only per node?
3. Should `models:endpoint/2` cache, or is reading the environment on each call cheap enough (Antodon reads it)?
