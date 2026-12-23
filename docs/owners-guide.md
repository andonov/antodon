# eAgent for component owners and device owners

A guide for teams that want long-lived owner agents for their software components (for example a simulation
manager) or devices (vending machines, thermochemical reactors): what eAgent is, how it is built, and the HTTP API
an external agent or service uses. The examples use a team called **Acme**, whose instances' ids start with
`acme-`.

| What | Where |
|---|---|
| API for your containers (on a Docker network shared only with eAgent) | `http://eagent:8080`, with your client token |
| API for processes on eAgent's machine | `http://127.0.0.1:8080`, with your client token |
| Dashboard and pages | `http://<eagent>/eagents`, after signing in at `/login` |

---

## 1. What an eAgent instance is

An **instance** is one long-lived owner agent for one target: a software
component, a device, a component of a plant, or a person. You create it with
a JSON **profile** (name, kind, metrics with normal ranges, documentation,
tools, owner, dependencies). From then on it:

- **answers questions about its target** through an 8-phase pipeline:
  routine requests are answered by a **learned procedure** in milliseconds
  without any model; everything else goes to the local LLM (any OpenAI-compatible
  server), which reads the target's metrics and documentation with
  tools;
- **learns** from outcomes: when a model answer is confirmed (by the target's
  metrics afterwards, or by a person's feedback) it becomes a procedure that
  matures from *progenitor* to *committed* (answers locally) to *mature*, or
  is *retired* if it stops working;
- **watches its target** on a schedule: metrics outside their normal ranges
  open an **alert**, and the instance's model writes an analysis of it;
- **works with other owners**: it knows the instances its component depends
  on and can ask their owners (`ask_owner`), and its alerts include their
  state;
- **leaves decisions to a person**: anything that would change the target
  (an API write) waits for the instance's human owner to approve on the
  dashboard; optionally newly learned procedures do too.

Each instance has its own memory: procedures, run history, alerts and its
documentation domain. Its model calls are keyed as their own project in the
stack (for example `/srv/eagent/instances/<id>`), so they show up per instance
in the FVLLMP dashboards.

### How this fits your own component-owner agent

Your component-owner agent produces proposals and passes them to your
development team's board. eAgent can be the **owner behind each component or device**: the
part that knows the target over time, watches it and answers about it.
A practical split:

| Your component-owner-agent | eAgent instance (one per component/device) |
|---|---|
| decides what to propose, talks to your people, posts L3 cards | holds the target's documentation, metrics, history and learned routines |
| asks the instance for facts and diagnoses (`/chat`) | answers routine questions locally, deep ones through the model |
| reacts to alerts (polls `/api/v1/alerts`) | detects abnormal values, analyses them, includes dependencies |
| gives verdicts on answers (`/feedback`) | turns confirmed answers into procedures |
| | asks related owners (other instances) when a cause lies outside its target |

---

## 2. Architecture

```
          browsers (sign in at /login)              services (Bearer token)
                    └──────────────┬───────────────────────────┘
                                   ▼
 ┌──────────────────────────── eagent (one Erlang node, or a cluster of them) ─────────────────────┐
 │  web       HTTP/WebSocket API, dashboard and pages (Cowboy), auth: API token, client tokens      │
 │  agents    instances (profiles), the 8-phase pipeline, fast path + procedures, monitoring,       │
 │            alerts, owner approvals, owners asking each other, device metrics, tools, stats      │
 │  learn     tracing every run, outcome signals (metrics, feedback), learning cycles, rules       │
 │  stem      the pipeline's phase events, the tool circuit breaker                                 │
 │  tools     MCP client (HTTP, SSE, stdio) for tools from MCP servers                              │
 │  sandbox   isolated code runs (alcove: Linux namespaces, chroot, rlimits, seccomp)               │
 │  ncm       Next-Concept Modeling: local coarse-to-fine text models (PyTorch, behind a port)      │
 │  models    model clients (OpenAI-compatible) · vecstore local vector store · mqtt_bridge         │
 └───────┬───────────────────────────────┬─────────────────────────────┬───────────────────────────┘
         ▼                               ▼                             ▼
  a local model server             an embeddings server           an MQTT broker (optional:
  (OpenAI-compatible: vLLM,        (nomic-embed-text)             device metrics in,
  llama.cpp, Ollama; in FVLLMP                                    alerts and approvals out)
  through its router, pearl)
```

### One request (`POST /api/v1/instances/:id/chat`)

| Phase | What happens |
|---|---|
| 1 perceive | the request in the instance's terms: normalised text, numbers, the profile's metrics it mentions |
| 2 adapt | fast path allowed? similarity threshold, writes allowed, who asks |
| 3 skill_match | a learned procedure (exact or by similarity) that may run now |
| 4 reason | skipped for a procedure; otherwise the local LLM with the instance's tools |
| 5 plan | the procedure's steps, or the tool calls the model chose |
| 6 execute | replay the steps (metrics, API reads) or the model's calls; a replay that fails or finds an abnormal value **hands over to the model** with the reason |
| 7 learn | count the procedure's use; a model answer may become a new procedure |
| 8 respond | the reply, the path taken (`fast` / `deep`), and a `run_id` for feedback |

The dashboard shows each run's phases and where its procedure stands in the
learning loop.

### Technologies

| Area | Technology |
|---|---|
| Runtime | Erlang/OTP 27, one rebar3 umbrella (apps above), Debian-based Docker image |
| HTTP / WebSocket | Cowboy 2.12, JSON (jsx) |
| State | ETS for reads, Mnesia on disk for durability, in the `/data` volume (profiles, procedures, runs, alerts, approvals, metrics) |
| Retrieval | vecstore (eAgent's local vector store): meaning (nomic-embed-text embeddings) and words (BM25), ranked together |
| Models | a local OpenAI-compatible server (in FVLLMP: Qwen3-Coder-Next through its router, pearl) |
| Learning | the `learn` app (agentlearn): run traces, outcome scoring from metrics and feedback, procedure maturity (STEM-style lifecycle) |
| Tools | built-in (device metrics, device API, knowledge base, translation, ask_owner), MCP servers (client from BeamAI) |
| Isolation | alcove sandbox for code runs (user/pid/net namespaces, chroot, rlimits, seccomp) |
| Local generators | NCM (HazyResearch) in Python/PyTorch, behind an Erlang port (German→English translation) |
| Messaging | MQTT (emqtt), optional |
| Front door | a sign-in page for browsers (a token, or Gitea); Bearer tokens for services |

---

## 3. Access

### Tokens

Services authenticate with a **Bearer token** on every request:

```
Authorization: Bearer <token>
```

Your team gets a **client token** (handed over separately, never in git or
chat). It is scoped to an **instance-id prefix**; Acme's prefix is
**`acme-`**. With it you can:

- create, change and delete instances whose id starts with `acme-`, chat with
  them, give feedback, manage their procedures;
- send metrics for `acme-…` devices;
- index and search documentation in knowledge domains starting with `acme-`;
- read the dashboard data about your instances: statistics, alerts,
  approvals, runs and monitoring with `?instance=<one of yours>` (required),
  the owners map and the instance list (both show only your instances).

You see nothing about other teams' instances.

Anything else answers **403**: other teams' instances, owner decisions
(approvals are decided by people on the dashboard), the sandbox, tools
configuration, examples.

What a client may put in a profile is limited too (403 with the field
otherwise):

- `depends_on` / `consults` only `acme-…` instances (your owners can ask each
  other, not other teams');
- `tools` only from `knowledge_base_retrieval`, `device_metrics`,
  `device_api`, `translate_de_en`, `ask_owner`;
- no `mcp_tools`; `api_base_url` under a URL your team may call. Setting
  another one is a proposal: the rest of the profile is saved (**202**,
  `"api_base_url": {"status": "waiting for the operator", "approval": …}`),
  and once the operator approves it on the dashboard the instance gets it
  and your team may use URLs under it;
- `docs_domain`, when given, must start with `acme-` (by default it is the
  instance id).

An instance always searches only its own documentation domain.

### From where

- **Your containers**: eAgent runs in a container too and is on the Docker
  network **`eagent-acme`**, which only eAgent and Acme's
  containers join. Add it to your service (e.g. the component-owner-agent)
  as an external network and call `http://eagent:8080`:

  ```yaml
  services:
    coa-agent:
      networks:
        - default
        - eagent-acme
      environment:
        - EAGENT_URL=http://eagent:8080
        - EAGENT_TOKEN_FILE=/run/secrets/eagent_token   # or however you pass secrets

  networks:
    eagent-acme:
      external: true
  ```

  From that network only eAgent is reachable (not the model servers or
  other stack services), and only with your token.
- **Processes on eAgent's machine**: `http://127.0.0.1:8080`.
- **Browsers**: sign in at `/login` with your client token: the dashboard then shows only your team's instances, their
  statistics, alerts, history and owners map. Owner decisions need a
  person's token (below).

### People

Each owner can have a personal token (`AGENTS_PEOPLE_TOKENS`, handed over
like the client token): it sees what your team's token sees and may also
acknowledge your alerts and decide your owners' requests, on the dashboard
or with `POST /api/v1/approvals/:id/approve|reject`. The decision records
that person; a URL proposal stays the operator's to decide.
`GET /api/v1/whoami` says who a token is.

People with an account on the operator's Gitea server can also **sign in with Gitea**
instead of handling a token: the dashboard's sign-in page (or
`/auth/login`) sends them to Gitea and back; the operator lists which
accounts may sign in, and for which team.

With `owner.contact` an e-mail address, the owner gets a mail when
something waits for a decision or an alert opens (once the operator has
set up mail; at most one per instance and kind in 15 minutes).

### Errors

JSON bodies, `{"error": "..."}` and sometimes `field` / `reason`:
400 invalid input, 401 no or wrong token, 403 outside your scope, 404 not
found, 409 conflict, 413 body too large, 429 a limit (below), 502/503 a
model or worker failed, 504 timeout.

### Limits

Per team: 600 requests a minute and 300 requests a hour that need the
model (answers from learned procedures do not count); the operator can
change them for your team. Past one: **429** with `Retry-After` (seconds)
and `{"error", "limit", "retry_after_s"}`. `GET /api/v1/whoami` shows the
current use (`limits`).

---

## 4. API reference

All bodies are JSON. Ids: letters, digits, `_`, `-`, `.`, at most 128
characters, not starting with `.`; yours start with `acme-`.

**Version and description.** The API is versioned: every path below starts
with `/api/v1`. Its OpenAPI 3 description is at `GET /api/v1/openapi.json`
(your token opens it); each operation's `x-eagent-scope` says whether a
client token may call it (`client`) or only the operator (`operator`). The
earlier paths (`/api/profiles`, `/api/devices`, `/api/knowledge/vector`,
`/api/eagents/…`) still work for now and answer with a `Deprecation`
header and a `Link` to their `/api/v1` path: move to `/api/v1`. An unknown
path under `/api` answers `404 {"error": "not found", "path": …}`.

### 4.1 Instances (profiles)

| Request | What |
|---|---|
| `PUT /api/v1/instances/:id` | create or replace an instance (body: profile below) → `{"profile": {...}}` |
| `GET /api/v1/instances` | your instances: `{"profiles": [{"id", "name", "kind", "agent_id"}]}` |
| `GET /api/v1/instances/:id` | `{"profile", "docs": {"domain", "indexed"}, "metrics": {"declared", "reporting", "declared_not_reporting", "reporting_not_declared"}, "agent": {"running"}}` |
| `DELETE /api/v1/instances/:id` | delete it, its procedures; its alerts resolve |
| `GET /api/v1/instances/:id/prompt` | the system prompt its model gets |
| `POST /api/v1/instances/:id/agent` | start its agent now (it starts on first use anyway); `?restart=true` |

Saving a profile restarts the instance's agent (and its related owners')
on next use, so changes apply at once.

**Profile fields**

| Field | Type | Meaning |
|---|---|---|
| `id` | string | optional in the body; must match the URL |
| `name` | string | required |
| `kind` | `"device"` (default), `"software"`, `"component"`, `"person"` | what the instance adapts to |
| `description` | string | one or two sentences; shown to related owners too |
| `metrics` | `[{"name", "unit"?, "min"?, "max"?, "description"?}]` | what it measures; `min`/`max` are the **normal range** (monitoring and the fast path use them) |
| `docs_domain` | string | its documentation domain (default: derived from the id) |
| `tools` | list | default `["knowledge_base_retrieval", "device_metrics"]`; `"translate_de_en"` adds local German→English translation |
| `api_base_url` | URL | the target's own HTTP API; adds the `device_api` tool |
| `api_access` | `"read"` (default, GET only) or `"read_write"` | writes wait for the owner's approval |
| `instructions` | string | extra guidance for its model (how to answer, what to check) |
| `owner` | `{"name", "contact"?}` | the responsible person; with an owner, writes wait for approval |
| `approval` | `{"writes"?: bool (default true with an owner), "procedures"?: bool (default false), "expire_hours"?: 24}` | what waits for the owner |
| `monitor` | `{"enabled"?, "every_minutes"?: 5, "window_minutes"?: 10, "checks"?: ["routine request", ...], "analyze"?: true, "cooldown_minutes"?: 60}` | proactive monitoring; on by default when a metric has a range |
| `depends_on` | list of instance ids | the components it depends on: related owners it may ask; their state goes into its alerts |
| `consults` | list of instance ids | other owners it may ask (not dependencies) |
| `fast_path` | bool (default true) | false: every request goes to the model |
| `fast_path_threshold` | 0..1 (default 0.92) | how similar a request must be to a learned one |
| `fast_path_writes` | bool (default false) | may a learned procedure that changes the target run without the model |
| `model` | string | a specific model instead of the stack default |
| `max_tool_rounds` | 1..30 | tool-call rounds per request (default 5, or the node's `EAGENT_MAX_TOOL_ROUNDS`); with it, the model sees "round N of M" after each round. For work, not only answers: a planner reading a repository needs more than a device owner reading a metric |
| `temperature` | 0..2 | how much the model may vary its answer; **0** where it must be exact (a card, a schema, a term the program reads). Left out: the caller's creativity, else the model server's own default |
| `output_schema` | JSON schema | the answer must be JSON of this shape: an answer that is not is restated once with the server holding the output to the schema |

### 4.2 Asking an instance

`POST /api/v1/instances/:id/chat`

```json
{"message": "What is the cabinet temperature now?", "mode": "auto", "requester": "co-agent",
 "conversation_id": "proposal-118"}
```

- `mode`: `"auto"` (default: a learned procedure if one fits, else the
  model) or `"deep"` (always the model: diagnoses, explanations).
- `requester`: who asks, kept with the run (prefixed with your client name).
- `max_tool_rounds`, `output_schema`, `temperature` (optional): this request's own, over the
  profile's (see the profile fields). Work in stages asks for a different shape
  at each stage: a survey, an outline, then each part in detail.
- `conversation_id` (optional): keeps separate conversations of one
  requester apart (e.g. one per ticket or proposal).

**Long requests as jobs.** A request that takes minutes (a plan in stages,
a long analysis) need not hold an HTTP connection open: `POST
/api/v1/instances/{id}/jobs` takes the same body and answers `202` at once
with a `job_id`; `GET /api/v1/instances/{id}/jobs/{job_id}` returns
`"status": "running"`, then `"done"` with `result` (exactly what `chat`
returns) or `"failed"` with `error`. Poll every few seconds. At most 4 jobs
run at once per instance (`429` beyond). A job is visible only to the
client that started it, is kept 24 hours after it finishes, and is lost if
eAgent restarts (`404`: start it again).

Each requester (and conversation) has its own history with the instance's
model: follow-up questions see that requester's earlier turns, never
another requester's. Monitoring analyses and other owners' questions have
no history; they are answered from fresh data.

Response (main fields):

```json
{
  "reply": "The cabinet temperature is 5.8 °C, within its normal range (2 to 8 °C).",
  "path": "fast",                 // fast = learned procedure, no model; deep = the model
  "procedure": "proc_…",          // the procedure that answered (fast) or null
  "escalated": null,              // why a replay handed over to the model, if it did
  "learned": "learned",           // learned | merged | skipped | null: did this run teach a procedure
  "run_id": "…",                  // for feedback
  "duration_ms": 12,
  "phase_trace": [ {"phase": "perceive", "ms": 0, "data": {…}}, … ],
  "learning": true
}
```

A deep answer takes seconds (more when the model is busy); a learned answer
takes milliseconds. Time out generously (5 minutes).

When the main model is busy for long or unreachable, a smaller model
answers instead and the response says so: `"model_fallback":
"qwen2.5-3b-instruct"` (otherwise null). Treat such answers as less
reliable for diagnoses; ask again later with `"mode": "deep"` if it matters.

### 4.3 Feedback: teaching an instance

`POST /api/v1/instances/:id/feedback`

```json
{"run_id": "…", "helpful": true}
```

Your verdict on one answer, final for that run. A helpful model answer to a
routine question becomes a committed procedure, so the next similar
question is answered locally. Not helpful counts against its procedure
(retired after poor results). Without feedback, outcomes come from the
target's metrics after the run.

When an answer was wrong, say what is right:

```json
{"run_id": "…", "helpful": false, "correct_answer": "The valve V7 is closed; open it to 40 %."}
```

The question then joins the instance's golden set (4.10), checked against
your answer from then on → the response has `"golden_case": "case_…"`.
Your correction is also what eAgent's learning reads: corrections that
share a point (a convention, a unit, a step people expect) become a rule
for the instance, used for its other questions too.

Answers that state live readings are never kept as text to repeat: only
the way they read the data is learned, and replayed with fresh readings.

### 4.4 Procedures (what an instance learned)

| Request | What |
|---|---|
| `GET /api/v1/instances/:id/procedures` | `{"procedures": [{"id", "example", "kind", "status", "steps", "uses", "model_runs", "created_at", "committed_at", "last_used_at", …}]}` |
| `PUT /api/v1/instances/:id/procedures/:proc` | `{"status": "committed" \| "retired" \| "progenitor"}`: approve, retire, reset |
| `DELETE /api/v1/instances/:id/procedures/:proc` | forget it |

A procedure generalises a little: the same question with other numbers
("over the last 30 minutes" / "60 minutes") reuses it when the number is an
argument of its steps (a *slot*, listed in `slots`); runs whose steps differ
only in incidental arguments (a metric's window, the wording of a question
to another owner) count towards the same procedure. Other numbers must
match ("pump 2" is not "pump 3").

### 4.5 Metrics

`POST /api/v1/devices/:id/metrics` (the instance id is the device id)

```json
{"temperature_c": 5.8, "stock_slot_a3": 2}
```
or with a timestamp (ms):
```json
{"ts": 1792104000000, "metrics": {"temperature_c": 5.8}}
```
→ `{"stored": 2, "rejected": []}`. Numbers only; metric names `[A-Za-z0-9_.:-]`, at most 128 characters.

| Request | What |
|---|---|
| `GET /api/v1/devices/:id/metrics` | the device's metrics |
| `GET /api/v1/devices/:id/metrics?metric=temperature_c&window_minutes=60&limit=100` | summary (count, min, max, mean, stddev, last, trend per minute) and samples |

Samples are kept 7 days. Send at least every few minutes for the metrics
monitoring watches. MQTT (`devices/<id>/metrics`, same JSON) is available
when the operator enables the bridge.

### 4.6 Documentation (knowledge)

The instance searches its domain (`docs_domain`, by default its id) before
answering about behaviour, configuration, errors or procedures, and says
which source it used.

`POST /api/v1/knowledge/ingest`

```json
{"domain": "acme-vend-07", "source": "VM-300 service manual.md",
 "text": "…the whole document…", "format": "markdown"}
```

→ `{"status": "ingested", "domain", "source", "chunks", "replaced"}`.
Re-ingesting a source replaces its earlier chunks. A raw file also works:
`POST /api/v1/knowledge/ingest?domain=acme-vend-07&source=manual.md` with
the file as the body (up to 20 MB).

| Request | What |
|---|---|
| `POST /api/v1/knowledge/search` | `{"domain", "query", "k"?: 5}` → `{"results": [{"score", "id", "metadata"}]}` |
| `GET /api/v1/knowledge/:domain/stats` | chunk counts |
| `DELETE /api/v1/knowledge/:domain?source=manual.md` | remove one source |

### 4.7 Monitoring and alerts

| Request | What |
|---|---|
| `GET /api/v1/alerts?status=open\|all&instance=:id` | an instance's alerts, newest first (`instance` required with a client token) |
| `GET /api/v1/monitor?instance=:id` | its last check |

An alert:

```json
{"id": "alert_…", "instance": "acme-reactor-2", "kind": "metric", "key": "metric:temperature_c",
 "metric": "temperature_c", "value": 712, "unit": "°C", "min": 450, "max": 650,
 "window": {"min": 640, "mean": 671, "max": 712, "count": 9},
 "status": "open",                    // open | acknowledged | resolved
 "opened_at": 1792104000000,
 "analysis_status": "done",           // running | done | failed
 "analysis": "…what the instance's model found and recommends…",
 "dependencies": [{"id": "acme-heater-2", "state": "abnormal", "abnormal": ["power_kw = 18.5 kW"]}],
 "run_id": "…"}
```

An alert resolves by itself when the value is back in range. Poll every
minute or so; with the MQTT bridge enabled, alerts are also published on
`eagent/alerts/<instance>`.

### 4.8 Owner decisions

| Request | What |
|---|---|
| `GET /api/v1/approvals?status=pending\|all&instance=:id` | what waits for an instance's human owner (without `instance`: all of yours): writes to the target, and (if set) new procedures |
| `POST /api/v1/approvals/:id/approve` or `/reject` | `{"note"?}`: decide (a person's token; the decision records the person) |

Owners decide on the dashboard (Waiting for the owner) or with the call
above, using their personal token; the team's client token can read but
not decide. Webhooks (`approval.requested`, 4.11) and the owner's mail
announce new requests.

### 4.9 Dashboard data

| Request | What |
|---|---|
| `GET /api/v1/stats?window=1h\|24h\|7d\|30d&instance=:id` (instance required with a client token) | runs, local vs model, latencies, learning, outcomes (`totals`: `runs`, `fast`, `deep`, `local_share`, `escalated`, `errors`) |
| `GET /api/v1/runs?instance=:id&limit=50` | recent runs with their phase traces |
| `GET /api/v1/map` | your instances with health and owner, and the `depends_on` / `consults` edges between them |
| `GET /api/v1/health` | no token needed |

`stats` also has `quality` (per instance too): of the runs, how many read
the target (`read_data`), used the documentation (`used_docs`) and named a
source from it (`cited_source`), stated a metric's value without reading it
(`unfounded_value`) or said they don't know (`said_unknown`). Heuristics,
for trends.

### 4.10 Golden set: checks on answers

Questions with checks on their answers, per instance. They run through the
instance as your requests do (learned procedures included), but nothing
is learned, counted or traced, and they run again after every change to
the profile. A case that passed in the previous run and fails now opens an
alert of kind `golden` (4.7) until it passes again.

| Request | What |
|---|---|
| `GET /api/v1/instances/:id/golden` | `{"cases": [...], "last_run": {...}}` |
| `POST /api/v1/instances/:id/golden` | add a case (body below) |
| `PUT /api/v1/instances/:id/golden/:case` | create or replace a case with this id |
| `DELETE /api/v1/instances/:id/golden/:case` | delete it |
| `POST /api/v1/instances/:id/golden/run` | run all cases now → 202; results in `last_run` (a deep answer takes seconds each) |

```json
{"question": "What is the cabinet temperature now?",
 "checks": [{"type": "metric", "metric": "cabinet_temp_c", "tolerance_pct": 5},
            {"type": "uses_tool", "tool": "device_metrics"},
            {"type": "contains", "text": "°C"}]}
```

Checks (all must pass): `contains` / `not_contains` + `text`; `metric` +
`metric` (the answer states its current value); `uses_tool` + `tool`;
`reference` + `answer` (the instance's model judges whether the answer
agrees with this one; what `correct_answer` in feedback creates). At most
100 cases, 20 checks each.


### 4.11 Push instead of polling: webhooks, MQTT, history

**Webhooks**: eAgent posts events to your endpoint.

| Request | What |
|---|---|
| `POST /api/v1/webhooks` | `{"url", "events"?: ["alert.opened", ...] (default all), "instances"?: [...]}` → the hook **with its secret (shown once)** |
| `GET /api/v1/webhooks` | your hooks and the event types |
| `GET /api/v1/webhooks/:id` | one hook with its last 20 deliveries |
| `DELETE /api/v1/webhooks/:id` | delete it |
| `POST /api/v1/webhooks/:id/test` | send a `webhook.test` event now |

The URL must be under a prefix your team may call (as for `api_base_url`).
Event types: `alert.opened`, `alert.analysed`, `alert.acknowledged`,
`alert.resolved`, `approval.requested`, `approval.decided`,
`approval.expired`, `procedure.committed`, `procedure.retired`,
`golden.finished`, `owner.asked`, `profile.changed`, `instance.deleted`.

A delivery: `POST` with body `{"id", "type", "instance", "at", "data"}` and
headers `x-eagent-event`, `x-eagent-delivery`, `x-eagent-timestamp` (ms),
`x-eagent-signature: v1=<hex HMAC-SHA256(secret, "<timestamp>.<body>")>`.
Check the signature and that the timestamp is recent; answer 2xx within
5 s. Otherwise it is tried again after 1 s, 10 s, 1 min and 5 min.

```python
import hmac, hashlib
def valid(secret, headers, body):
    ts = headers["x-eagent-timestamp"]
    mac = hmac.new(secret.encode(), f"{ts}.".encode() + body, hashlib.sha256).hexdigest()
    return hmac.compare_digest(headers["x-eagent-signature"], "v1=" + mac)
```

A complete receiver (standard-library Python: signature and timestamp
checked, repeated deliveries ignored, 204 at once, events handled in a
worker thread) is `docs/examples/eagent_webhook_receiver.py` (also in your
handover folder). Start it before creating the webhook: eAgent checks that
the URL's host resolves on its networks (e.g. `http://coa-agent:8099/eagent`
on `eagent-acme`).

**Your MQTT broker**: on request, the operator connects eAgent to your
broker (e.g. EMQX on the `eagent-acme` network): messages on your
topic patterns (e.g. `factory/{device}/telemetry`, the same JSON as 4.5)
become metrics of `acme-<device>`, and events about your instances are
published on a topic of yours (e.g. `factory/eagent/{instance}/events`).

**History**: `GET /api/v1/instances/:id/timeline?since=&until=&types=&limit=`
→ the instance's events, newest first, kept 90 days (also on the
dashboard, History).

### 4.12 Fleets: templates

Many instances from one template, e.g. a fleet of vending machines:

| Request | What |
|---|---|
| `PUT /api/v1/templates/acme-vm300` | `{"description", "profile": {... "name": "Vending machine {name}", "description": "VM-300 at {site}" ...}}` |
| `POST /api/v1/templates/acme-vm300/instances` | `{"instances": [{"id": "acme-vm-07", "vars": {"name": "07", "site": "Plovdiv"}}, ...]}` (≤ 200) → per instance `created`, `updated` or `error` |
| `GET /api/v1/templates/acme-vm300/fleet` | the instances with health, runs, procedures, latest metrics |
| `GET /api/v1/templates`, `GET` / `DELETE /api/v1/templates/:tid` | list, show, delete (instances stay) |

Placeholders: `{id}`, `{name}` (the id when not given) and any `{var}`.
Template ids start with your prefix. When a procedure of one machine
becomes trusted, the other machines of the template get a copy for their
own device; each still needs one confirmed answer of its own model before
it answers locally.
---

## 5. Recipes

The curl lines assume `T` holds your client token and `E` is eAgent's URL
(`http://eagent:8080` from your containers, `http://127.0.0.1:8080` on eAgent's machine).

### 5.1 A software component owner: the Simulation manager

```bash
curl -s -X PUT $E/api/v1/instances/acme-simmgr -H "Authorization: Bearer $T" -H 'content-type: application/json' -d '{
  "name": "Simulation manager",
  "kind": "software",
  "description": "Schedules and runs Acme's simulations on the GPU workers.",
  "metrics": [
    {"name": "queue_length",   "min": 0, "max": 50,  "description": "simulations waiting"},
    {"name": "run_minutes_p95","unit": "min", "min": 0, "max": 45, "description": "95th percentile run time"},
    {"name": "failed_runs_1h", "min": 0, "max": 2,   "description": "failed runs in the last hour"},
    {"name": "workers_up",     "min": 2, "max": 16,  "description": "available GPU workers"}
  ],
  "owner": {"name": "Simulation team lead", "contact": "…"},
  "depends_on": ["acme-gpu-pool"],
  "instructions": "For current values read them with device_metrics (summary, window_minutes 15) and answer in one sentence with the value and unit. For failures, check the runbook first."
}'

# its runbook and architecture notes
curl -s -X POST $E/api/v1/knowledge/ingest -H "Authorization: Bearer $T" -H 'content-type: application/json' \
  -d "$(jq -n --rawfile t simmgr-runbook.md '{domain:"acme-simmgr", source:"runbook.md", text:$t, format:"markdown"}')"

# metrics from the service, e.g. every minute
curl -s -X POST $E/api/v1/devices/acme-simmgr/metrics -H "Authorization: Bearer $T" -H 'content-type: application/json' \
  -d '{"queue_length": 7, "run_minutes_p95": 31, "failed_runs_1h": 0, "workers_up": 6}'
```

If the simulation manager has an HTTP API (status, job list), ask the
operator to allow its base URL for clients and add
`"api_base_url": "http://…", "api_access": "read"`: the instance can then
read it with `device_api`.

### 5.2 A device owner: a vending machine

```json
{
  "name": "Vending machine VM-07 (hall B)",
  "kind": "device",
  "description": "Refrigerated snack and drink machine, cashless and coins.",
  "metrics": [
    {"name": "cabinet_temp_c", "unit": "°C", "min": 2, "max": 8, "description": "cooling compartment"},
    {"name": "empty_slots", "min": 0, "max": 6, "description": "slots out of stock"},
    {"name": "coin_box_pct", "unit": "%", "min": 0, "max": 90, "description": "coin box fill"},
    {"name": "door_open", "min": 0, "max": 0, "description": "1 when the service door is open"},
    {"name": "payment_errors_1h", "min": 0, "max": 3}
  ],
  "owner": {"name": "Facility service (hall B)"},
  "monitor": {"every_minutes": 5, "window_minutes": 15,
              "checks": ["Is the cabinet temperature within range?"]},
  "instructions": "Answer stock and temperature questions with the current values. For faults, use the service manual and say which section."
}
```

PUT it to `/api/v1/instances/acme-vm-07`, ingest the service manual into domain
`acme-vm-07`, and send metrics from the machine's telemetry. A fleet is one
instance per machine; a shared supply (e.g. the refill route) can be its own
instance that the machines `depends_on`.

### 5.3 A device owner with strict control: a thermochemical reactor

```json
{
  "name": "Thermochemical reactor R2",
  "kind": "device",
  "description": "Packed-bed thermochemical storage reactor, line 2.",
  "metrics": [
    {"name": "bed_temp_c", "unit": "°C", "min": 450, "max": 650},
    {"name": "pressure_bar", "unit": "bar", "min": 0.8, "max": 3.5},
    {"name": "heater_power_kw", "unit": "kW", "min": 0, "max": 15},
    {"name": "steam_flow_kg_h", "unit": "kg/h", "min": 2, "max": 12},
    {"name": "conversion_pct", "unit": "%", "min": 60, "max": 100}
  ],
  "owner": {"name": "Reactor R2 responsible engineer", "contact": "…"},
  "approval": {"writes": true, "procedures": true, "expire_hours": 4},
  "api_base_url": "http://<reactor controller>/api",
  "api_access": "read",
  "fast_path_writes": false,
  "depends_on": ["acme-heater-2", "acme-steam-gen-2"],
  "monitor": {"every_minutes": 1, "window_minutes": 5, "cooldown_minutes": 30},
  "instructions": "Never propose changing setpoints without stating the safety limits from the operating manual. For any abnormal value, check the heater and steam generator owners first."
}
```

- `api_access: "read"` keeps the controller read-only; switching to
  `"read_write"` makes every write wait for the engineer's approval anyway.
- `approval.procedures: true` makes the engineer approve each learned
  routine before it answers without the model.
- The heater and steam generator are instances too (`acme-heater-2`,
  `acme-steam-gen-2`): R2's alerts carry their state, and R2's model asks
  their owners when a cause may be upstream.

### 5.4 Integrating your component-owner-agent

A minimal loop, in any language (Python shown):

```python
import os, requests, time
E = os.environ.get("EAGENT_URL", "http://eagent:8080")
H = {"Authorization": f"Bearer {TOKEN}"}

def ask(instance, question, deep=False):
    r = requests.post(f"{E}/api/v1/instances/{instance}/chat", headers=H, timeout=300,
                      json={"message": question, "mode": "deep" if deep else "auto",
                            "requester": "component-owner-agent"})
    r.raise_for_status()
    return r.json()          # reply, path, run_id, …

def feedback(instance, run_id, helpful):
    requests.post(f"{E}/api/v1/instances/{instance}/feedback", headers=H, timeout=30,
                  json={"run_id": run_id, "helpful": helpful}).raise_for_status()

seen = set()
while True:
    mine = requests.get(f"{E}/api/v1/instances", headers=H, timeout=30).json()["profiles"]
    for inst in [p["id"] for p in mine]:
        alerts = requests.get(f"{E}/api/v1/alerts", params={"status": "open", "instance": inst},
                              headers=H, timeout=30).json()["alerts"]
        for a in alerts:
            if a["id"] not in seen and a.get("analysis_status") == "done":
                seen.add(a["id"])
                # e.g. turn the analysis into a proposal for your development team's board
                handle_alert(a["instance"], a["key"], a["analysis"], a.get("dependencies", []))
    time.sleep(60)
```

Good practice:

- One instance per component or device, ids `acme-<name>`; set `depends_on`
  to mirror the real dependencies.
- Give each instance its documentation (manuals, runbooks, interface specs)
  before relying on its answers.
- Send metrics regularly and declare normal ranges: monitoring, the fast
  path's checks and the alert analyses depend on them.
- Ask routine questions in the same words each time and give feedback on
  the first answers: that is how they become local procedures.
- Use `"mode": "deep"` for diagnoses and explanations.
- Keep humans as owners (`owner`) for anything that changes a real device.

---

## 6. Limits and good to know

- **Model latency.** Deep answers use the shared local vLLM; seconds
  normally, a minute or more when it is busy. Learned answers do not use it.
- **Learning needs feedback or metrics.** Without either, model answers stay
  model answers. Corrections (`correct_answer`) teach the most.
- **Learned rules are measured.** About one model answer in ten is asked
  without the instance's learned rules, to compare; the operator's learning
  report (`GET /api/v1/learning/report`, mailed weekly) says whether they help.
- **Procedures are per instance** and keyed by the request's wording;
  very different wordings learn separately.
- **Asking other owners** works between related instances only, at most two
  hops, no cycles.
- **Metrics** are kept 7 days; they are not deleted with an instance.
- **The translation tool** (NCM, German→English) is fast and local but can
  garble numbers or names: instruct the instance to check it against the
  original (see the "German supplier documents" example).
- **Everything is on this host**: no data leaves it; model calls go to the
  local vLLM only.
- **Examples**: the operator's `/examples` page has three playable
  scenarios (a dosing line with three owners, a web service with a database,
  German supplier notices) that show every feature end to end; a demo on
  request.

Questions and requests (API base URLs for your devices, MQTT, a container
network attachment, more client prefixes): the FVLLMP operator.
