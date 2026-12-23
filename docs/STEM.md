# eAgent and the STEM Agent paper

eAgent's design started from the concepts of **STEM Agent: A Self-Adapting, Tool-Enabled, Extensible Architecture
for Multi-Protocol AI Agent Systems**, by Alfred Shen and Aaron Shen, [arXiv:2603.22359](https://arxiv.org/abs/2603.22359)
(March 2026). Two of its ideas are at eAgent's core: **an eight-phase cognitive pipeline** for every request, and
**skills that mature like differentiating stem cells**, from a first pattern to a trusted routine, and are removed
(apoptosis) when they fail. eAgent's `stem` app is named after it.

eAgent then took its own path, driven by owner agents for real devices and components, so it implements some of
the paper's concepts closely, changes others, and leaves some out. This page says which, and is updated as the
rest is added.

## The cognitive pipeline

The paper: Perceive → Adapt → Skill Match → Reason → Plan → Execute → Learn → Respond, where a skill at least
*committed* short-circuits Reason and Plan. eAgent runs the same eight phases, in the same order, with the same
short-circuit (`eagent_pipeline`):

| phase | the paper | eAgent |
|---|---|---|
| **perceive** | intent (10 categories), complexity (3 levels), entities | the intent (one of ten: status, diagnosis, action, how-to, explanation, analysis, creative, code, proof, chat) and the complexity (simple, medium, complex), by rules on the words (`eagent_strategy`, no model); and the request in the instance's terms: normalised text, its numbers, the instance's metrics it mentions |
| **adapt** | loads the caller's profile; adjusts ten behaviour parameters | the caller's profile (`eagent_callers`) and the ten parameters derived from it and from the request, the reasoning strategy, the mode (fast path allowed, deep, monitoring), the similarity threshold, whether fast writes are allowed |
| **skill_match** | an acquired skill matching the intent; *committed* or *mature* runs without reasoning | a learned procedure matching the request, exactly or by similarity of meaning, with the same numbers and metrics; *committed* or *mature* runs without the model |
| **reason** | a strategy chosen by rules: ReAct, Reflexion, internal debate, chain-of-thought | the same four, chosen by the paper's rules in the adapt phase: a request that needs the instance's tools gets ReAct, a complex one Reflexion, an analysis or creative request internal debate, the rest chain-of-thought; a profile can fix one (`reasoning`). Each shapes the model's instructions; Reflexion adds a real second pass, the draft reviewed against what the tools returned. |
| **plan** | an LLM plan with a dependency graph | the procedure's steps, or the tool calls the model chose. No explicit plan graph. |
| **execute** | MCP tool calls | built-in tools and MCP tools; a replayed procedure **hands over to the model** when a step fails or a reading is outside its normal range |
| **learn** | update the caller profile; record the skill's outcome; try to crystallize | count the procedure's use; a model answer may become a procedure; the outcome comes later, from the device's metrics or a person's verdict (golden sets check answers, and teach nothing) |
| **respond** | format for the caller's style | the reply, the path (`fast` or `deep`) and a `run_id` for feedback |

## Skills: the maturation lifecycle

| | the paper | eAgent (`fast_path`) |
|---|---|---|
| **what a skill is** | a trigger (intents, domains, entity types), an action sequence, maturity data | a procedure: a request's normalised text and embedding, the tool calls that answered it, with **slots** (a number that may differ next time), and its maturity |
| **progenitor** (crystallization) | when at least 3 episodes share an action key and topic words appear in at least 50% of them | from **one** model answer whose tool calls qualify: faster to learn, and still never run without the model until trusted |
| **committed** | after 3 successful activations at a success rate of at least 0.6; short-circuits Reason → Plan | after `fast_path_min_confirmations` (default 1) of its runs **scored success by an outcome signal** (the device's metrics after a settle period, a person's feedback, or what a read-only answer read and stated), or approved by hand. Where the owner approves procedures, it waits for that decision first. |
| **mature** | after 10 successful activations; matching priority | after 10 fast runs without a failure |
| **apoptosis** | success rate below 0.3 after at least 10 activations | stricter: the answer it was learned from scored failure (a person marked it wrong), at any stage; a committed procedure's fast run that scores failure, or a mature one's scored fast runs below 70% (at least 3 scored); or retired by hand |
| **matching** | by intent and keywords (embedding-based matching is future work in the paper) | by meaning (embeddings, a similarity threshold, default 0.92) or by shared words without embeddings, with the same numbers and the same metrics as its example |

The main difference is **what counts as success.** In the paper an activation succeeds when its execution does. In
eAgent a procedure is trusted only when the world confirms its answer: the device's readings after the action, or a
person. A procedure that would mislead an operator must never become routine.

## Memory

| the paper | eAgent |
|---|---|
| **episodic:** interaction episodes with embeddings (PostgreSQL + pgvector) | every run traced, with its phases (the `learn` app, Mnesia), and conversations per requester |
| **semantic:** knowledge triples in concept graphs | each instance's documentation in its own domain of the vector store (`vecstore`: meaning and words together), rules learned from corrections (`learn`), and **knowledge triples** (`eagent_triples`): facts as (subject, predicate, object), extracted by the model from each passage of a document and from a person's correct answers, or added by hand, each with its source. A document search returns the triples about what the question names beside its passages. An instance keeps them with `"knowledge_graph": true` (one model call per passage, in the background, one at a time); `/api/v1/knowledge/:domain/triples` lists, adds, removes and re-extracts them. |
| **procedural:** successful strategies and tool patterns | the learned procedures, above |
| **user context:** per-caller history and profile, GDPR forget-me | conversations per requester, and the caller's profile (above), which can be forgotten: `DELETE /api/v1/callers/:id` |

## Tools, protocols and agents

| | the paper | eAgent |
|---|---|---|
| **tools** | MCP-native | built-in tools (metrics, device API, documents, calculation, sandbox, Lean proofs, asking another owner) and MCP servers; eAgent's coding tools are an MCP server (`code_mcp`) |
| **protocols** | A2A, AG-UI, A2UI, UCP and AP2 behind one gateway | an HTTP API (OpenAPI), WebSocket, MCP and MQTT, and **A2A 1.0** (its JSON-RPC binding): each instance is an agent with its Agent Card; SendMessage, GetTask, ListTasks and CancelTask; no streaming or push notifications yet. Not yet: AG-UI, A2UI, UCP and AP2. Commerce appears only as a demo (x402). |
| **agents together** | future work: a STEM Platform composing many agents | owners ask the owners they depend on or consult, across the nodes of a cluster; FVLLMP's development teams act on an owner's approved proposals |
| **caller profiler** | 20+ dimensions learned by an exponential moving average, confidence-gated | the same: 21 dimensions (style 5, principles 4, philosophy 8, habits 4) from each request's words, learned by an exponential moving average (α = 0.1), confidence n/(n+10). The ten behaviour parameters start at the paper's defaults and move towards the learned values with the confidence; from 0.2 they act: the temperature (creativity), the tool rounds (max plan steps), the passages a search returns (memory breadth), a pause to check the course every few tool rounds (self-reflection), the strategy (reasoning depth: Reflexion for a deep thinker's medium request, chain-of-thought instead of Reflexion for a shallow one), and the prompt (length, structure, language, alternatives, stating uncertainty, suggestions, checking with tools). Public visitors, other owners and monitoring are never profiled; a profile can be read and forgotten (`/api/v1/callers`). |
| **evaluation** | 413 unit and protocol tests with a mocked model; no task benchmark | unit and integration tests, live tests against real models, and a coding benchmark against Claude Code and Hermes ([BENCHMARK.md](BENCHMARK.md)) |

## In short

eAgent keeps the paper's **pipeline** and its **skill lifecycle**, and goes beyond it where an owner agent needs
to: skills matched by meaning, trust earned from real outcomes, an owner's approval before a procedure acts, and
replay that hands abnormal cases back to the model. It now also selects a reasoning strategy per request and profiles its callers, with the ten behaviour parameters,
as the paper does, keeps knowledge triples, and speaks A2A 1.0. Of the paper's five interaction protocols it leaves
out, so far, AG-UI, A2UI, UCP and AP2.
