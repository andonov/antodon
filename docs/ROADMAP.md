---
title: "eAgent: Detailed Implementation Roadmap"
subtitle: "From outcome-based procedure learning to a trustworthy industrial owner-agent runtime"
author: "Implementation proposal"
date: "2 December 2026 (revised 3 December 2026)"
lang: en
---

\newpage

# Executive recommendation {.unnumbered}

Build eAgent around one promise: **a persistent owner agent can understand one physical or software target, monitor it continuously, learn routine procedures from verified outcomes, and act only within explicit authority.**

The roadmap should not optimize for the number of integrations or agent-framework features. It should optimize for trustworthiness and evidence. The first release objective is not autonomous control; it is an owner agent that can monitor one real target, explain what it observes, execute validated read-only routines without repeated model calls, and recover safely when dependencies fail.

The recommended sequence is:

1. **Make learning dependable.** Improve promotion evidence, procedure versioning, invalidation, rollback and tests before broadening autonomy.
2. **Make behaviour observable and independently testable.** Add end-to-end traces and a reproducible evaluation suite.
3. **Prove one industrial vertical slice.** Build a connector contract, start with read-only OPC UA, and add contextual time-series analysis.
4. **Introduce governed actions.** Add per-tag policies, human approvals, deterministic interlocks and a formal-verification gate before any controlled actuation.
5. **Scale learning carefully across a fleet.** Transfer candidate insights, not blind trust; retain local validation and ownership.

The most important product distinction is between learning a routine and earning authority to perform an action. A procedure that has learned how to read a sensor should never gain permission to write a setpoint merely because it has been used successfully many times.

## The owner's priority (3 December 2026) {.unnumbered}

**Two workstreams go first, in this order, ahead of A to F:**
1. **Workstream G: reasoning.** It needs to be measured, checked and chosen by evidence.
2. **Workstream H: coding capability.** It builds on G.

**Why:** eAgent is also the coding agent of FVLLMP's development teams (FVLLMP's L2), and its reasoning quality bounds
both its answers and its code.

**Workstreams A to F keep their content and their order relative to each other,** after G and H. Release gate A,
trustworthy read-only learning, is not weakened by this. Where G or H touches procedures or outcomes, it uses A's
evidence model.

## 1. Scope, assumptions and current baseline

### 1.1 What this roadmap is optimizing for

The primary target is a self-hosted runtime for persistent owners of physical equipment and software components. The roadmap assumes that each owner agent has a defined target, target-specific documentation and history, a bounded set of telemetry sources and tools, and an identifiable human or operational owner.

The first flagship vertical should be **industrial equipment monitoring and maintenance support**. This gives the project a concrete proving ground for long-lived state, changing operating conditions, noisy measurements, evidence-backed learning, offline operation and safety controls. Software-component ownership can continue in parallel where existing capabilities make it inexpensive, but it should not displace the industrial proof point.

### 1.2 Planning assumptions

The 12-month horizon is a planning estimate, not a delivery commitment. It assumes a small team of approximately three to four experienced engineers, access to an industrial-domain engineer or operator for requirements and acceptance, and at least one representative test environment. A smaller team should keep the same ordering and extend the calendar rather than compress safety work.

The roadmap assumes the project continues to use Erlang/OTP as its primary runtime and local OpenAI-compatible inference endpoints as the default reasoning backend. It does not assume that eAgent must become a general-purpose agent SDK or a hosted service.

### 1.3 Verified baseline versus proposed work

The public repository describes an eight-phase request pipeline: perceive, adapt, skill match, reason, plan, execute, learn and respond. Its STEM documentation says committed or mature procedures can short-circuit reasoning and planning. The current fast-path source describes the procedure states as progenitor, committed, awaiting approval, mature and retired. It also documents escalation to the model when a replay step fails or a reading is outside a configured normal range.

The critical current constraint is that `fast_path_min_confirmations` defaults to **1**. The source also says fast-path writes are disabled unless the profile allows them. These are useful starting safeguards, but the promotion threshold and action model need to be made more explicit before the system is trusted around physical equipment.

The coding benchmark is a useful internal experiment, but it is not sufficient as a public comparative evaluation: the documented third round reran eAgent after tool improvements while comparison-agent results came from the earlier round. The roadmap therefore treats reproducible evaluation as an engineering deliverable, not just documentation.

**Checked against the code on 3 December 2026** (main at `8c7f2af`):
- `fast_path_min_confirmations` does default to 1;
- fast-path writes are off unless the profile's `fast_path_writes` is true;
- the benchmark's round 3 re-ran eAgent only.

**Not described above, and already present:**
- **Reasoning strategies chosen by rules** (`eagent_strategy`: react, cot, reflexion, debate). Reflexion adds a review
  pass; debate is today only an instruction to the model.
- **Coding:** the coding tools (generic and Erlang-aware, `code_mcp`) and a staged coding driver (locate, edit, check,
  fix, commit). In the round-3 comparison, eAgent passed 18 of 24 cards.
- **The agent network** (December 2026, with the Averato team): hybrid post-quantum identities, memberships, signed
  proposals, agent to agent, and a marketplace with on-chain escrow signed by the agent's own key.

This document distinguishes:

- **Existing / documented:** behaviour described in the current public repository at the time this roadmap was prepared.
- **Proposed:** new requirements, components, policies, schemas or acceptance criteria recommended here.
- **Planning estimate:** indicative sequencing or effort that must be refined after a code-level design review.

### 1.4 What is explicitly out of scope

Do not start by building a general graph or workflow DSL, a visual workflow editor, a plugin marketplace, a hosted SaaS product, a second runtime in another language, or fine-tuning infrastructure. These may be useful in other products, but they do not prove eAgent's core thesis.

Do not enable unconstrained autonomous physical control as a roadmap milestone. The goal is bounded, explainable and authorized action, not unrestricted autonomy.

---

# 2. Workstream A: Make procedural learning dependable

**Priority:** P0 / foundational  
**Primary window:** Months 0-2  
**Outcome:** A procedure becomes reusable only when the evidence appropriate to its risk class supports it; failure, drift or invalidation can remove it safely.

This is the central workstream. If the learned-procedure mechanism is unreliable, the project loses its differentiator. More connectors and a better dashboard would only make an unreliable mechanism more widely available.

## 2.1 Separate execution success from outcome success

A tool call returning successfully does not necessarily mean the operation achieved the intended result. For example, an API may accept a command even though a machine does not reach the requested state. Likewise, a successful read does not prove that the interpretation or recommendation built from it was correct.

The implementation should represent at least four distinct facts:

1. **Transport success:** the tool or connector returned a valid response.
2. **Execution success:** the planned steps completed without a technical error.
3. **Task outcome:** the target reached the intended, observable state or the answer passed an appropriate correctness check.
4. **Operational safety:** no safety constraint, interlock or policy was violated during or after execution.

These facts must not be collapsed into one generic `success` flag. They have different evidence sources and different consequences for learning.

### Proposed outcome record

Each outcome event should be append-only and linked to the originating run and procedure version. A conceptual record could contain:

| Field | Purpose |
|---|---|
| `outcome_id` | Unique immutable outcome identifier |
| `run_id` | Execution that produced the candidate evidence |
| `procedure_id` / `procedure_version` | Exact learned artifact being evaluated |
| `evidence_class` | Metric, read-consistency, human verdict, test, or policy event |
| `result` | Success, failure, inconclusive, or invalidated |
| `observed_at` | Time the evidence was collected |
| `settle_window` | Delay/window used before judging a delayed outcome |
| `source_ref` | Reference to measurement, feedback, test report or approval |
| `quality` | Completeness, freshness and quality of the evidence source |
| `policy_version` | Policy that governed the execution |
| `notes` | Human-readable explanation, without replacing structured evidence |

Do not overwrite earlier evidence when an outcome is corrected. Append a superseding event and preserve the original record for audit.

## 2.2 Classify evidence and define promotion gates

A human feedback click, a deterministic test, a sensor measurement and a successful API response are not interchangeable. The system should make evidence type explicit and use risk-specific gates rather than one opaque confidence score.

Recommended evidence classes:

| Evidence class | Example | What it can establish | Main limitation |
|---|---|---|---|
| Read consistency | Procedure read a value and the answer accurately stated it | The procedure reproduced a read-only answer correctly at that moment | Does not prove a diagnosis or future prediction |
| Metric outcome | Target metric reached an expected range after a settle period | An observable target outcome followed the run | Correlation may not prove causation; sensors may be faulty |
| Human verdict | Owner marks an answer or result correct | An accountable reviewer accepted the result | Feedback may be mistaken or inconsistent |
| Deterministic test | Replay passes a fixture or regression test | Defined behaviour is repeatable under test conditions | Test coverage may not represent the live environment |
| Policy / safety event | Interlock passed, was blocked, or was overridden | The policy engine enforced a specific rule | Passing an interlock does not prove the equipment is safe overall |
| Formal proof | A property of a formal model was proven | The encoded model satisfies the stated property | Does not prove the model matches the physical plant |

### Proposed promotion policy by procedure class

| Procedure class | Promotion requirement | Execution after promotion |
|---|---|---|
| Read-only answer or read steps | At least three independent successful evaluations across separate runs; freshness and data-quality checks pass | Model-free read replay allowed within scope and validity window |
| Diagnostic summary | Multiple validated cases plus a golden-set or owner review appropriate to the target | May reuse retrieval and formatting steps; escalate when evidence is novel or abnormal |
| Action proposal | Repeated correct proposal generation and explicit owner acceptance | May generate proposals; it does not gain write authority |
| Write-capable action | Separate authorization, deterministic preconditions, dry-run or shadow evidence, formal contract where applicable, and explicit owner approval | Execute only through the policy-enforcing action gateway; no automatic authority transfer from read success |

The proposed threshold of three is a safer starting point than the current default of one, but it is not a universal statistical guarantee. The implementation should also require evidence diversity and independence: three outcomes from the same duplicated telemetry sample should not count as three independent confirmations.

For high-consequence operations, the number of observations alone is insufficient. Approval, interlock checks, proof obligations and a controlled commissioning process remain mandatory.

## 2.3 Introduce a shadow stage before committed execution

Add a proposed **shadow** or **candidate-validation** stage between progenitor and committed. In this stage, eAgent matches the procedure but does not let it control the user-visible answer or perform writes. It executes in a comparison mode, where appropriate, and records what the procedure would have returned versus what the normal reasoning path returned.

For read-only procedures, compare:

- tool identity and arguments;
- values, units, timestamps and quality flags;
- answer claims against the actual data read;
- missing metrics or unexpected extra metrics;
- the result under changed but permitted numeric slots.

For action procedures, shadow mode must never send a real write. It can validate the plan, resolve the target, evaluate preconditions and produce a dry-run trace. The dry-run result must be clearly labelled as non-execution.

Promotion should be an explicit transition with a recorded reason and evidence references. A procedure should not move to committed solely because its use count reached a threshold.

## 2.4 Make procedure versions immutable and dependency-aware

A learned procedure is an executable artifact. It should be versioned like code, not silently mutated like a cache entry.

Each version should retain:

- the normalized request template and matching constraints;
- the ordered tool steps, arguments and permitted slots;
- the target instance and target identity;
- the documentation, profile and policy versions used when learned;
- the source run and model identity, if a model produced it;
- the evidence ledger and promotion decision;
- the allowed execution class: read-only, proposal or action;
- creation, promotion, retirement and expiry timestamps;
- any formal specification and proof reference;
- the previous version and reason for replacement.

When a dependency changes, mark affected procedures for revalidation. Examples include a metric rename, a unit change, a connector mapping change, a tool schema change, a documentation revision that changes an operating limit, or a policy update. Not every documentation edit needs to invalidate every procedure; use explicit dependency references so invalidation is targeted and explainable.

A retired version should remain available for audit but should no longer match for execution. Rollback should restore a prior known-good version only after checking that its dependencies and permissions are still valid. Rollback must not re-enable a procedure whose authority has since been revoked.

## 2.5 Harden matching and replay

The current fast path already constrains matches by numbers and metric mentions, and escalates on failed steps or out-of-range readings. Extend these safeguards with explicit execution checks:

- Match against a typed procedure signature, not only free text and embedding similarity.
- Require exact target identity and target configuration compatibility.
- Reject missing, stale or low-quality telemetry rather than treating it as normal.
- Enforce unit conversion and numeric bounds before filling slots.
- Recheck preconditions immediately before each consequential step.
- Do not retry writes automatically unless the operation is explicitly idempotent and its state is re-read first.
- Stop replay when the target state diverges from the state expected by the procedure.
- Escalate when an unrecognized tool result or schema appears.
- Record each decision to continue, stop, escalate or retire.

For a multi-step procedure, define which steps are safe to retry and which require manual recovery. A process restart must not cause a write to be issued twice merely because the caller did not receive the first response.

## 2.6 Automatic retirement and quarantine

Preserve the current idea of retirement on scored failure, but introduce a distinction between **retired** and **quarantined**:

- **Quarantined:** temporarily unavailable while evidence is incomplete, a dependency changed, a sensor is suspect or a review is pending.
- **Retired:** rejected for future execution because evidence shows the procedure is wrong, unsafe or obsolete.

This distinction avoids discarding a good procedure because of a temporary data-quality problem, while ensuring it is not used during the uncertain period.

A safety-policy violation should trigger immediate blocking regardless of the statistical success rate. Repeated inconclusive outcomes should lower availability or require review; they should not be counted as successes.

## 2.7 Dashboard and operator experience

Add a procedure detail view with:

- current lifecycle state and permitted execution class;
- matching conditions and examples of accepted/rejected matches;
- evidence timeline with source and quality;
- success, failure and inconclusive counts by evidence class;
- promotion, quarantine, rollback and retirement explanations;
- dependency versions and invalidation status;
- estimated model calls and latency saved;
- instances where the procedure is available or offered;
- an operator action history.

Every lifecycle decision should be explainable in plain language, for example: “Not promoted: only two independent metric outcomes are available” or “Quarantined: the pressure tag mapping changed after this procedure was validated.”

## 2.8 Acceptance tests for Workstream A

Do not call this workstream complete until the test suite demonstrates:

1. A procedure cannot become committed after one positive signal under the default policy.
2. Repeated copies of the same evidence event do not count as independent confirmations.
3. A human positive click cannot override a failed deterministic safety check.
4. A stale or bad-quality sensor reading cannot be interpreted as a successful outcome.
5. A changed metric mapping or unit invalidates or quarantines affected procedures.
6. A failed committed replay is stopped, recorded and retired or quarantined according to policy.
7. A failed mature procedure is removed from matching after the specified failure rule.
8. A restart during replay does not duplicate a non-idempotent write.
9. A retired or quarantined procedure cannot be selected by semantic similarity.
10. Audit history preserves the evidence and policy that caused each state transition.

**Release gate A:** routine read procedures become model-free only after independent evidence; failed, stale, incompatible or unauthorized procedures are blocked with an explainable reason.

---

# 3. Workstream B: Separate intelligence from authority

**Priority:** P0 for architecture; P2 for controlled actuation  
**Primary window:** design in Months 0-2; implementation in Months 5-9  
**Outcome:** LLM output and learned procedures cannot grant themselves permission to change a target.

The runtime should treat the model as an advisor and planner, not as the ultimate authorization system. The same separation should apply to learned procedures: learning a sequence does not grant the sequence authority to execute.

## 3.1 Define three distinct operation classes

Use an explicit operation classification in profiles, tool metadata, procedure records and audit events:

1. **Read:** inspect state, retrieve documents, list or query information.
2. **Propose:** prepare a recommendation or a possible change without applying it.
3. **Act:** make an externally observable change, including writing a register, changing a setpoint, sending a command or modifying a software service.

A proposal is not an action. A tool should not be considered read-only simply because it is invoked through an HTTP GET if it has side effects; capability classification must be based on the real semantics of the operation.

## 3.2 Use a policy enforcement point outside the model

All actions should pass through one deterministic action gateway. Tools and connectors must not expose an alternate write path that bypasses it.

The action gateway should validate, in order:

1. Authenticated principal and role.
2. Ownership and authorization for the target instance.
3. Operation class and tool capability.
4. Target/tag allowlist.
5. Current policy version.
6. Required human approval and its expiry.
7. Freshness and quality of the measurements used as preconditions.
8. Interlock conditions and operating envelope.
9. Rate, magnitude and frequency limits.
10. Idempotency and duplicate-execution safeguards.
11. Audit event creation before dispatch.

The gateway should return a structured decision: `allowed`, `blocked`, `approval_required`, `stale_evidence`, or `indeterminate`. An LLM must not be able to override a blocked decision by rewriting the request.

## 3.3 Define tag-level policies

A profile-wide `fast_path_writes` switch is too coarse for industrial use. Introduce per-tag or per-operation policy declarations.

A conceptual policy might state:

```yaml
asset: reactor_R101

points:
  pressure:
    read: true
    write: false
    unit: bar

  valve_XV307:
    read: true
    write: true
    value_range: [0, 100]
    requires_approval: true
    preconditions:
      - reactor_state == "standby"
      - pressure < 3.0
      - emergency_stop == false
    max_change_per_command: 5
    stale_after_seconds: 2
```

This is an illustrative schema, not a proposed drop-in configuration format. The final model needs typed expressions, schema validation, policy versioning and a defined precedence model.

A policy should support:

- allowed operations and value ranges;
- preconditions and postconditions;
- operating modes and state-dependent permissions;
- maximum rate of change;
- cool-down or minimum interval between writes;
- required human roles and approval quorum;
- evidence freshness requirements;
- emergency-stop and maintenance-mode handling;
- explicit deny rules that take precedence over allow rules.

## 3.4 Design approvals as expiring, scoped capabilities

Approvals should be objects with a precise scope, not unstructured chat messages.

An approval should identify:

- the target and operation;
- exact parameter values or a narrow permitted range;
- the procedure and policy versions;
- the approver and their authority;
- the reason and supporting evidence;
- when the approval was granted and when it expires;
- whether it is one-time or reusable within a bounded scope.

If the plan changes after approval, approval should be invalidated. If the data used to approve the action becomes stale, the gateway should block execution and request re-evaluation.

## 3.5 Make write execution recoverable

External writes introduce distributed-systems failure modes: the target may accept a command while the agent times out before receiving the acknowledgement. A blind retry can duplicate the action.

For every write operation define:

- whether it is idempotent;
- how the target state is read back;
- how a timeout is resolved;
- how duplicate requests are detected;
- how partial multi-step execution is recovered;
- which operations require operator intervention.

Use an operation identifier or idempotency key where the target protocol supports it. For protocols that do not, prefer a state-based reconciliation step over automatic retry. A write should have an explicit pre-state, intended post-state and verification condition.

Introduce an instance-level and system-level **kill switch** that blocks new writes. Define whether already dispatched operations can be cancelled; do not imply that a command can be recalled after the device has received it.

## 3.6 Formal verification as one gate, not a magic guarantee

The existing Lean 4 integration is a useful foundation for checking deterministic contracts. Use it to verify properties such as:

- a commanded value is within the declared range;
- the action is permitted only in specified machine states;
- pressure, temperature or other preconditions are respected;
- a procedure cannot reach a forbidden state under the formal model;
- the postcondition is implied by the action model and assumptions.

Store the formal specification, proof artifact or proof hash, Lean/toolchain version, procedure version and assumptions together.

Be explicit about the assurance boundary: a proof establishes a property of the model and assumptions. It does not prove that the sensors are calibrated, the PLC behaves as expected, the wiring is correct or the formal model is an accurate representation of the plant. Formal verification must sit alongside commissioning, simulation, hardware interlocks and operational safety review.

## 3.7 Acceptance tests for Workstream B

- A model-generated tool call cannot bypass the action gateway.
- A procedure learned from read-only behaviour cannot acquire write permissions.
- A policy denial cannot be overridden by user wording or model reasoning.
- Expired, altered or out-of-scope approvals are rejected.
- A stale sensor value blocks an action whose precondition depends on it.
- A duplicate request does not execute a non-idempotent operation twice.
- A timeout is resolved by reading target state or entering an explicit unknown/recovery state.
- The kill switch prevents new writes across all supported connectors.
- Audit records show who authorized an operation, which policy was evaluated and what the target reported afterward.
- A failed or missing formal proof blocks actions marked as requiring proof.

**Release gate B:** every supported write is narrow, explicitly authorized, policy-checked, observable and recoverable. Autonomous physical control remains disabled unless the customer separately approves a validated operating envelope.

---

# 4. Workstream C: Build a reusable industrial connector and telemetry foundation

**Priority:** P1  
**Primary window:** Months 2-6  
**Outcome:** One industrial asset can be monitored reliably through a reusable connector contract and normalized telemetry model.

Do not implement several protocols as unrelated integrations. Establish a supervised connector architecture first, then implement the first protocol against that contract.

## 4.1 Connector contract

A connector should own protocol-specific connection details and expose a protocol-neutral interface to the owner-agent runtime. It should not own learning policy, LLM prompts or action authorization.

Conceptual responsibilities:

- connect and authenticate;
- discover available points and metadata;
- read one or more points;
- subscribe to updates when the protocol supports it;
- report connection and point health;
- reconnect with bounded backoff;
- close cleanly and release resources;
- expose protocol capabilities, including whether writes are supported;
- translate protocol errors into a shared error taxonomy.

A possible behaviour surface is:

```erlang
-callback connect(Config) -> {ok, State} | {error, Reason}.
-callback discover(State) -> {ok, Points, State} | {error, Reason, State}.
-callback read(PointIds, State) -> {ok, Readings, State} | {error, Reason, State}.
-callback subscribe(PointIds, Options, State) -> {ok, Subscription, State} | {error, Reason, State}.
-callback health(State) -> Health.
-callback disconnect(State) -> ok.
```

This is illustrative Erlang behaviour design. The production contract must also define callback timeout semantics, ownership of sockets, cancellation, backpressure, subscription lifecycle and supervision behaviour.

## 4.2 Normalize telemetry before it reaches learning

Every connector should map protocol-specific payloads to a common reading envelope:

| Field | Meaning |
|---|---|
| `asset_id` | Owning asset or component |
| `point_id` | Stable eAgent identifier for the measurement |
| `source_point_id` | Original protocol address, such as OPC UA NodeId |
| `value` | Typed value |
| `unit` | UCUM-compatible or otherwise explicitly governed unit |
| `source_timestamp` | Timestamp assigned by the source, if available |
| `received_timestamp` | Time eAgent received the reading |
| `quality` | Good, uncertain, bad, stale or source-specific mapping |
| `status_code` | Original protocol status where available |
| `connector_id` | Connector instance and version |
| `sequence` | Sequence or ordering information, where available |

Never silently treat missing quality as good. Preserve source timestamps and distinguish them from receive times so delayed and out-of-order data can be handled.

Add a point registry that maps protocol addresses to stable asset tags, units, expected ranges, sampling expectations, criticality and ownership. Changes to this mapping must be versioned because they can invalidate learned procedures and historical baselines.

## 4.3 Implement OPC UA first, read-only

OPC UA is the recommended first industrial connector because it offers structured discovery, typed nodes, subscriptions, status codes and security mechanisms needed for a reusable industrial integration.

The first release should support:

1. Endpoint discovery and configured endpoint selection.
2. Security policy and message security configuration supported by the selected client library.
3. Certificate trust management and explicit rejection of untrusted endpoints by default.
4. Anonymous or username authentication only when explicitly configured; certificate-based identity should be supported according to deployment needs.
5. Browse and point discovery with namespace and NodeId preservation.
6. Typed reads with source timestamps and status codes.
7. Monitored-item subscriptions with sampling and publishing configuration.
8. Reconnection and subscription restoration.
9. Health reporting for session, subscription and individual monitored points.
10. Read-only mode as the initial product default.

Do not implement arbitrary OPC UA method calls or writes in the first connector milestone. Add them only after the action gateway and policy model are in place.

### OPC UA test environment

Use a simulator or test server with representative node trees and failure injection. The suite should include:

- server restart during an active subscription;
- expired or untrusted certificate;
- failed authentication;
- namespace index change or remapping;
- unavailable node;
- bad or uncertain status code;
- source timestamp in the future or too old;
- burst of value changes and queue overflow;
- network interruption and recovery;
- duplicate or out-of-order updates.

The connector is not complete because it can read a value once. It is complete when it can sustain subscriptions, surface quality and recover predictably under failures.

## 4.4 Add Modbus TCP second

Modbus TCP should follow the connector contract, not precede it. Its initial scope should be read-only register access with explicit mapping for:

- unit/slave identifier;
- register address and count;
- function code;
- signedness and data width;
- byte and word ordering;
- scaling and engineering units;
- polling interval;
- device timeout and error state.

A Modbus register map is configuration, not a fact to infer. Test known values, endian variants, malformed responses, timeouts and gateway loss. Keep RTU serial transport as a later extension unless a first customer requires it.

SNMP can follow for infrastructure health. BACnet should wait until there is a concrete building-automation use case.

## 4.5 Bound telemetry storage and process load

Do not put unbounded high-frequency telemetry into an application store intended for transactional metadata. Define the storage contract separately:

- raw or downsampled retention policy;
- per-point sampling limits;
- aggregation intervals;
- maximum active subscriptions;
- backpressure and drop policy;
- persistent versus in-memory history;
- data export and retention controls.

A first implementation may keep short rolling windows locally and use an adapter for external time-series storage where retention, query volume or deployment scale requires it. The owner agent should not be tightly coupled to one time-series vendor.

**Release gate C:** an OPC UA test asset can be discovered, mapped, monitored and recovered through the connector interface; each reading preserves units, timestamps and quality; no write path is available in this milestone.

---

# 5. Workstream D: Add contextual anomaly detection and operational evidence

**Priority:** P1  
**Primary window:** Months 3-7  
**Outcome:** Alerts are based on operating context and data quality, not only static thresholds.

Fixed normal ranges are useful and should remain supported. They are not sufficient for predictive maintenance. The first anomaly-detection release should be explainable statistical methods, not a new opaque machine-learning subsystem.

## 5.1 Model operating context

A measurement is meaningful only in context. The same temperature or vibration can be normal at one load and abnormal at another.

For each monitored point, model:

- unit and engineering range;
- expected sampling frequency;
- data-quality state;
- asset operating mode;
- load, speed or other relevant contextual points;
- maintenance or calibration state;
- baseline period and seasonality where applicable.

The asset model should describe dependencies between points and components. For example, a pump's vibration can be interpreted alongside motor speed, flow and pressure. Avoid diagnosing from a single sensor when the target's operating context is available.

## 5.2 Start with transparent detectors

Build detectors in increasing complexity:

1. **Static limits:** existing low/high operating ranges and alarm thresholds.
2. **Rate of change:** detect rapid increases or decreases.
3. **Rolling statistics:** mean, median, variance and robust spread over defined windows.
4. **Robust deviation:** use median and median absolute deviation where spikes make mean/standard deviation unstable.
5. **EWMA or CUSUM:** detect gradual drift that a hard threshold may miss.
6. **Seasonal baselines:** compare against the expected time-of-day, day-of-week or operating-cycle profile when enough history exists.
7. **Multivariate context:** compare related points and operating mode before producing a diagnosis.

Every detector must report the rule, baseline, window, thresholds and points that contributed to its result. More advanced predictive models can be considered after enough labelled operational history exists.

## 5.3 Separate anomaly detection from diagnosis

The deterministic monitoring layer should decide that a signal is unusual and provide the evidence. The LLM can then help explain what the evidence may mean, retrieve relevant procedures and propose next checks.

An alert payload should contain:

- asset and point identifiers;
- observed values and timestamps;
- data quality and missing-data context;
- detector and version;
- baseline and comparison window;
- severity and confidence/uncertainty description;
- related metrics and operating mode;
- relevant documentation and recent events;
- recommended next observation or human check.

The language model must not invent a numeric confidence score. If the detector does not have a calibrated probability, report a rule-based severity or anomaly score and explain its meaning.

## 5.4 Alert lifecycle and noise control

Implement alert states such as open, acknowledged, investigating, resolved and suppressed. Correlate repeated readings into an incident rather than generating one notification per sample.

Add:

- debounce and persistence rules;
- hysteresis to avoid alert flapping;
- maintenance-window suppression;
- duplicate and correlated-alert grouping;
- escalation when an alert remains unacknowledged;
- operator feedback with a structured reason;
- post-incident review and outcome attachment.

Suppression must never hide critical interlock violations. Alert noise controls apply to notifications, not to the underlying safety gate.

## 5.5 Use incidents as learning evidence carefully

A maintenance intervention followed by improved readings is useful evidence, but it may not prove that the intervention caused the improvement. Store the sequence of observations, action, operating context and post-action measurements. Mark causal attribution as uncertain unless the test design supports it.

Do not automatically convert an anomaly diagnosis into a learned action procedure. At most, the system may learn a validated diagnostic checklist or read-only evidence-gathering routine. Actions remain subject to Workstream B.

**Release gate D:** the owner agent can detect at least a defined set of injected and real anomalies, explain the contributing signals, distinguish bad data from abnormal equipment behaviour, and manage alert lifecycle without excessive repeated notifications.

---

# 6. Workstream E: Observability, evaluation and release engineering

**Priority:** P1 / begins in Month 0  
**Primary window:** Months 0-4, then continuous  
**Outcome:** An outside team can understand, reproduce and challenge eAgent's behaviour.

Observability and evaluation should begin before the industrial connector work. They are how the team will know whether learning and monitoring improvements actually work.

## 6.1 OpenTelemetry traces

Represent one agent run as a trace. Use spans for the pipeline phases, model calls, tool calls, connector reads, procedure matching, approval evaluation, action execution and outcome scoring.

Recommended trace attributes include:

- `eagent.instance_id`;
- `eagent.asset_id`;
- `eagent.run_id`;
- `eagent.execution_path` (`fast`, `deep`, `monitoring`);
- `eagent.procedure_id` and version;
- `eagent.model.provider` and model identifier;
- `eagent.tool.name` and capability class;
- `eagent.outcome.class` and result;
- `eagent.policy.version`;
- `eagent.connector.protocol`;
- `eagent.approval.required` and decision.

Do not put raw prompts, credentials, personal data or unrestricted equipment payloads into span attributes. Add redaction, sampling and retention controls. Trace identifiers should correlate logs, metrics and audit events without turning telemetry into a second uncontrolled data store.

Expose Prometheus metrics for runtime health and aggregate costs, including model calls per execution path, fast-path hit rate, procedure promotion/retirement counts, connector health, alert counts, queue depth, retries and action blocks. Metrics should be low-cardinality; do not use asset IDs or run IDs as Prometheus labels.

## 6.2 Build a reproducible evaluation harness

Create a versioned test package that can run against a pinned eAgent build and a pinned local model endpoint. Keep separate suites for:

**A. Procedure learning**
- false promotion;
- delayed and noisy outcome;
- duplicate evidence;
- metric/configuration drift;
- semantic false match;
- slot substitution;
- retirement and rollback;
- crash and recovery.

**B. Monitoring and diagnosis**
- static limit excursions;
- gradual drift;
- spikes and recovery;
- sensor dropout;
- out-of-order data;
- changing operating mode;
- correlated signals;
- false alert and missed alert.

**C. Actions and governance**
- unauthorized role;
- expired approval;
- stale precondition;
- interlock failure;
- duplicate command;
- timeout with unknown result;
- kill switch;
- audit completeness.

**D. Coding agent**
- same task set, model, tools, time budget and judge for every contender;
- multiple repetitions;
- preregistered scoring rules;
- raw logs and diffs retained;
- no cross-round headline comparisons.

Report task-level results, confidence intervals where appropriate, failure categories, runtime and hardware details. Do not present one aggregate pass rate without its denominator and protocol.

## 6.3 Operational reliability tests

Add chaos and recovery scenarios: kill an agent process mid-run, restart a node, disconnect the model endpoint, lose a connector, fill a queue, corrupt or truncate a snapshot, expire a credential, and interrupt a deployment. Verify that the system fails closed for writes, preserves audit events and recovers without replaying non-idempotent operations.

## 6.4 Release discipline

Adopt:

- versioned configuration schemas and migrations;
- backward-compatibility policy for REST, A2A and MCP interfaces;
- reproducible builds and dependency inventory;
- security scanning and secret detection;
- signed release artifacts where feasible;
- upgrade and rollback tests;
- installation smoke tests on supported operating systems;
- documented minimum resource profiles;
- release notes that distinguish experimental from supported features.

**Release gate E:** each public release has reproducible tests, an installation test, an evaluation report, an upgrade/rollback test and a documented list of limitations.

---

# 7. Workstream F: Offline-first operation and fleet learning

**Priority:** P2 / strategic  
**Primary window:** offline foundation in Months 4-6; fleet work in Months 9-12  
**Outcome:** trusted local routines remain useful without a model server, and fleet-level knowledge is shared without transferring unearned trust.

## 7.1 Offline procedures-only mode

Add an explicit operating mode such as `offline_procedures_only`. It should be a declared mode with visible health status, not an accidental side effect of a model outage.

When the model endpoint is unavailable, an instance should be able to:

- execute valid, committed read-only procedures;
- collect and validate telemetry;
- evaluate static and statistical detectors;
- produce deterministic alerts;
- label requests that require reasoning as deferred or unavailable;
- queue bounded work that is safe to retry;
- reconcile queued work after reconnection.

It should not manufacture a diagnosis from missing evidence or use a stale cached answer where a live reading is required. The dashboard should show whether the agent is online, degraded or offline and which capabilities remain available.

Offline acceptance tests should include prolonged model unavailability, node restart while offline, telemetry interruption, queue overflow and recovery. No deferred action should execute automatically on reconnection unless its approval, preconditions and freshness requirements are still valid.

## 7.2 Fleet intelligence: share candidate insights, not authority

The long-term opportunity is population learning: several similar assets may reveal a common failure precursor. However, equipment with similar names may have different firmware, sensors, process conditions or operating envelopes.

Create a fleet layer that can aggregate anonymized or appropriately governed features and produce **candidate insights**. It should not copy a committed procedure to every instance.

A safe transfer flow is:

1. A source instance observes a pattern or validated diagnostic routine.
2. Fleet analysis identifies potentially compatible target instances.
3. The fleet layer creates a signed candidate insight with provenance and compatibility requirements.
4. Each target owner checks its own profile, versions, sensors and operating mode.
5. The target runs local shadow validation.
6. Local evidence and any required owner approval determine promotion.
7. Failure or incompatibility is reported back to the fleet layer.

This is a form of local validation with population-level assistance, not centralized authority.

## 7.3 Procedure registry and replication

Before large fleet deployment, version the replicated artifact and define consistency semantics. Each procedure package should include content hash, origin, compatibility metadata, policy requirements, evidence summary, version and signature.

Replication should be idempotent and conflict-aware. A sibling offer should not silently overwrite a local procedure. Preserve local changes and expose a clear review path for conflicts. Treat the registry as a distribution mechanism, not as a global trust oracle.

## 7.4 Fleet privacy and governance

Define what may leave an asset or site. Raw telemetry, operator feedback, maintenance records and documents may be sensitive. Support per-site retention and export rules, data minimization, access controls and an auditable record of shared information.

**Release gate F:** two or more compatible test instances can exchange candidate insights, validate them locally, retain provenance and reject incompatible or unsafe transfers. The originating instance cannot force a sibling to trust or execute its procedure.

---


# 8. Workstream G: Reasoning that is measured, checked and chosen by evidence

**Priority:** P0 (the owner's priority)  
**Primary window:** first  
**Outcome:** eAgent's answers carry claims a program has checked; the reasoning strategy for a request is chosen by
measured results, not by fixed rules; a hard step can be attempted several ways and the best kept by checks.

## 8.1 Baseline

- **The strategy** comes from rules on the request's words: tools → react, complex → reflexion, analysis or creative
  → debate, else cot. A profile can fix it.
- **Reflexion** reviews the draft against what the tools returned. **Debate** is only an instruction.
- **Some claims are already checked by a program:** arithmetic (`calculate`, and the working of the L2 team leaders'
  cases) and formal claims (Lean, `proof_honesty`).
- **Context is compacted** inside a run (`compact_tool_results`).
- **No suite measures** which strategy helps which kind of request.

## 8.2 A reasoning evaluation suite first

**What it is:** a versioned set of requests, each with an answer a program can judge, run against a pinned build and
a pinned model, several times.

**Its kinds:**
- device questions that need tools;
- multi-step arithmetic and unit handling;
- diagnosis from given evidence (golden findings);
- planning tasks (the L2 project manager's goals, with known good plans);
- structured answers against a schema.

**Every run records:**
- the strategy;
- the model calls and tokens;
- the time;
- the result of each check.

**The rule:** nothing in this workstream is called better without this suite saying so.

## 8.3 Claims checked by the program

**Extend what arithmetic and Lean already do to the claims an answer makes:**
- numbers and units it states, against the tool results they came from;
- names it cites (metrics, functions, files), against what exists;
- dates and order of events.

**Decide per instance** what an unchecked claim does: it is marked, sent back for one revision, or refused.

## 8.4 Strategy by evidence

**What:** record each run's strategy and its outcome (the suite, the owner's feedback, an L2 card's checks).

**How strategies are chosen:** per instance and request kind, by measured success and cost, with the rules as the
prior. A strategy is never switched on one result.

**"Debate" becomes real or goes:** either two passes with different instructions and a judge, or removed. The suite
decides.

## 8.5 Several attempts, the best kept by checks

**What:** for a step whose result a program can check (a structured answer, a calculation, a plan's constraints,
code under tests), make N candidates and keep the first or the best that passes, within a budget.

**Its place:** a building block, used by H.

## 8.6 Plans as data

**What:** for complex requests, a plan as a structured object (steps, the tool and expected evidence for each, stop
conditions), checked by the program before execution and followed step by step. Replanning is allowed only with a
recorded reason.

## 8.7 The structured-answer fixes

- **Keep a schema's property order through restatement.** vLLM constrains to the order given, and eAgent's maps lose
  it (found in L2 phase 2).
- **Let `calculate` be off per instance** (done, #74), and the learn analyser work under a scoped pearl token.

## 8.8 Acceptance

1. The suite runs from one command and reports per kind, per strategy, with repetitions.
2. A number in an answer that differs from its tool result is caught.
3. Strategy choice by evidence beats the fixed rules on the suite, or the rules stay.
4. N attempts with checks raise the pass rate on checkable steps at a stated cost.
5. Structured answers keep their schema's order.

**Release gate G:** reasoning changes are accepted only on the suite's evidence, and checked claims are the default
for numbers and names.

---

# 9. Workstream H: Coding capability

**Priority:** P0 (the owner's priority), after G  
**Primary window:** after G's suite and attempts exist  
**Outcome:** eAgent writes correct, tested code on the local model, on more kinds of change, measured fairly against
other agents. It is the developer of FVLLMP's L2 teams.

## 9.1 Baseline (the coding plan, steps 1 to 5 done)

- **Coding tools:** read, search, edit, write, build, test, diff, eval, history, os_doc, outline, read_function,
  replace_function, callers (xref).
- **The staged driver** (locate, edit, check, fix, commit; the program owns the end) runs as a script beside eAgent.
- **Round 3:** 18 of 24 cards; fastest; clean failures.
- **The limits round 3 showed:**
  - knowledge the model lacks (OS process groups, t8);
  - invented functions (t5);
  - a tool bug since fixed (`eval` and invalid UTF-8, t5 not re-run).

## 9.2 A fair, larger benchmark

- **One round, every contender run under the same protocol:** eAgent, Claude Code, Hermes. Same cards, model, tools,
  time and judge; at least three repetitions; preregistered scoring; raw logs and diffs kept.
- **More and broader cards:**
  - at least 20, from more than one code base;
  - kinds: bug, feature, tests, refactor, concurrency, cross-module.
- **Some non-Erlang cards** (Python, JavaScript) as a separate track.

## 9.3 The driver inside eAgent

**Move the staged driver into eAgent** as a job kind with its own API: a card in, a branch with commits out. Then
FVLLMP's L2 (`l2flow`, its phase 3) and any owner can use it, and its runs are traced and learnable.

## 9.4 Understanding the code base before editing

- **A repository map:** modules, exports, callers, recent changes, from xref and FVLLMP's code graph.
- **The locate stage asks the map first.** A change spanning several locations is planned (G's plans as data), then
  edited location by location.

## 9.5 Tests first, and checks that the model can't skip

- **Turn the card's acceptance into failing tests first,** then edit until they pass.
- **After the tests:** xref (no undefined functions: the invented-function failure), dialyzer on the touched modules,
  and a mutation check on the touched code, so weak tests are caught.
- **Fixes use G's several attempts:** N candidate fixes, ranked by the tests.

## 9.6 Knowledge the model lacks

- **Before compiling:** "does this function exist" against the OTP and project exports.
- **Retrieval** over OTP's documentation and the OS manual pages for the stage that needs them (`os_doc`, extended).
- **A second, larger model for the hardest stages** (planning a multi-location change, a failing fix after N
  attempts), when one is available on FVLLMP.

## 9.7 Learning from cards

- **Each card's outcome is evidence:** checks, the review, merged, reverted (A's evidence model).
- **What is learned:** which tool sequences and fix patterns work per kind of card, kept as rules visible per team.
- **Code procedures** ("add a record field and its accessors") come later, under A's promotion gates.

## 9.8 Beyond Erlang, and visual checks

- **Python and JavaScript tools** (outline, read/replace function, tests) for the L2 teams' projects.
- **A visual check for frontend cards:** a screenshot judged by the vision model against the card.

## 9.9 Acceptance

1. The fair benchmark is published with every contender in the same round, and eAgent's pass rate is stated with its
   denominator and spread.
2. The driver runs as an eAgent job; `l2flow` phase 3 uses it.
3. No commit references a function that doesn't exist (xref in the checks).
4. Tests are written before the fix on cards with stated acceptance; the mutation check rejects a weak test.
5. Pass rate on the larger card set improves over the round-3 baseline, on the same protocol.

**Release gate H:** eAgent is the default developer for at least one kind of card in an L2 team, on the owner's
decision, with its results measured as above.

---

# 10. Delivery sequence and milestones

This sequence intentionally overlaps observability with foundational learning work. The phase gates are more important than exact calendar boundaries.

| Period | Main objective | Concrete milestone |
|---|---|---|
| First (owner's priority) | Reasoning measured and checked (G) | Reasoning suite, checked claims, strategy by evidence, N attempts, plans as data, schema order |
| Then | Coding capability (H) | Fair benchmark, driver inside eAgent, repository map, tests first, knowledge checks, learning from cards |
| Month 0-1 | Establish baseline and learning controls | Evidence ledger, risk classes, default promotion policy, failure-injection tests, architecture decisions |
| Month 1-2 | Make procedures versioned and explainable | Shadow validation, immutable versions, dependency invalidation, quarantine/retirement, procedure diagnostics |
| Month 1-3 | Make runtime measurable | OpenTelemetry traces, metrics, reproducible evaluation harness, operational recovery tests |
| Month 2-4 | Create industrial connector foundation | Connector behaviour, normalized reading contract, point registry and simulator test harness |
| Month 3-6 | Deliver industrial monitoring slice | Read-only OPC UA, telemetry quality, rolling statistics, explainable anomaly alerts, offline read-only mode |
| Month 5-7 | Harden alerting and operating context | Context-aware baselines, alert lifecycle, sensor-health diagnosis, incident review loop |
| Month 6-9 | Controlled action capability | Policy gateway, per-tag permissions, expiring approvals, interlocks, Lean contract gate, write recovery |
| Month 9-12 | Fleet capability | Candidate insight exchange, local validation, versioned registry, replication and governance |

### Suggested engineering capacity allocation

Use this as a starting allocation, not a fixed staffing plan:

| Area | Approximate share during first 6 months |
|---|---:|
| Learning correctness and tests | 25% |
| Observability and evaluation | 15% |
| Connector and telemetry foundation | 30% |
| Anomaly detection and alerting | 20% |
| Documentation, deployment and security integration | 10% |

During Months 6-9, move capacity toward governance and action execution. During Months 9-12, allocate capacity to fleet learning only after the preceding gates have passed.

---

# 11. Definition of done: what must be demonstrated

The project should use evidence-based release gates rather than feature completion alone.

## Gate 1: trustworthy read-only learning

- A repeated read task can be served without model inference after meeting its evidence gate.
- The fast path returns fresh values when the procedure depends on live data.
- Bad, stale or missing telemetry causes escalation or an explicit uncertainty result.
- A single positive click cannot silently promote a procedure.
- A changed point mapping invalidates the affected procedure.
- A failed procedure is blocked and its lifecycle decision is visible.

## Gate 2: credible industrial monitoring

- An OPC UA asset can be browsed and mapped through the connector contract.
- Subscriptions recover after network and server interruptions.
- Every reading preserves source timestamp, receive timestamp, unit and quality.
- Anomaly tests detect known injected faults and distinguish sensor failure from equipment abnormality.
- Alerts are grouped, acknowledged and resolved without uncontrolled notification floods.
- Routine monitoring and committed read procedures work during model-server outage.

## Gate 3: governed action

- No write can bypass the policy gateway.
- Permissions are target-, operation- and point-specific.
- Preconditions are rechecked with fresh evidence immediately before dispatch.
- Human approval is scoped and expires.
- Duplicate and uncertain writes are handled without blind retries.
- A kill switch blocks all new writes.
- Formal proof is attached where the operation class requires it.
- A real commissioning and safety review is completed before live actuation.

## Gate 4: fleet intelligence

- A fleet candidate is traceable to its source evidence.
- Compatibility checks are explicit and repeatable.
- Each receiving instance validates locally before promotion.
- Replication never overwrites a local trusted procedure silently.
- Site data-sharing rules are enforced and auditable.

---

# 12. Key risks and mitigations

| Risk | Why it matters | Mitigation |
|---|---|---|
| False promotion | Wrong procedures can repeat bad answers or actions | Independent evidence, shadow mode, risk-based promotion and regression tests |
| Sensor fault mistaken for process outcome | Learning can encode bad telemetry as truth | Quality-aware scoring, sensor health checks and explicit inconclusive outcomes |
| Procedure drift | Configuration, tools or documentation change | Version dependencies and quarantine affected procedures |
| Duplicate write after timeout | Physical or software side effects can occur twice | Idempotency, read-after-timeout reconciliation and no blind retry |
| LLM overreach | Model output may look authoritative | External deterministic policy enforcement and constrained tool capabilities |
| Formal model mismatch | Proof may be valid while the plant differs from assumptions | Model validation, commissioning, independent hardware interlocks and documented assumptions |
| Alert fatigue | Excessive alerts reduce operator response | Grouping, hysteresis, severity and incident lifecycle |
| Telemetry growth | High-rate data can overwhelm local storage | Sampling budgets, aggregation, retention and optional external time-series adapters |
| Fleet negative transfer | A good procedure for one asset may be wrong for another | Candidate-only transfer, compatibility checks and local validation |
| Scope expansion | Too many protocols and platform features delay proof of value | One flagship asset type and strict phase gates |

---

# 13. First 30 days: a concrete starting plan

The first month should produce engineering evidence, not a broad refactor.

### Week 1: baseline and threat model

- Pin the repository revision and document the runtime/deployment baseline.
- Trace the current procedure lifecycle end to end, including when outcomes are scored.
- Identify every tool that can cause an external side effect.
- Document data sources, stale-data behaviour and current write paths.
- Write an initial threat model covering model endpoint, MCP tools, connector credentials, procedure store and approvals.

**Deliverables:** architecture map, risk register, baseline test report and list of write-capable paths.

### Week 2: evidence model and policy decisions

- Define outcome classes and what each can prove.
- Define risk classes for read, diagnostic, proposal and action procedures.
- Set a new default promotion threshold and the independence rule for confirmations.
- Define inconclusive, quarantine and retirement semantics.
- Decide which procedure dependencies trigger revalidation.

**Deliverables:** evidence schema proposal, lifecycle state diagram and promotion policy table.

### Week 3: tests and safe defaults

- Add tests for one-signal promotion, duplicate evidence, stale readings and failed outcomes.
- Add tests for process restart during replay.
- Verify that writes remain disabled unless explicitly enabled.
- Ensure test environments cannot reach real external equipment.

**Deliverables:** automated regression suite and hardened default configuration.

### Week 4: procedure versioning and visibility design

- Add immutable procedure version identifiers and source-run references.
- Record the reason for every promotion or retirement.
- Prototype a procedure history/diagnostics view.
- Define the trace attributes needed for procedure matching, replay and outcome scoring.

**Deliverables:** versioned procedure record design, UI prototype and OpenTelemetry instrumentation plan.

At the end of the month, hold a go/no-go review. Do not begin broad protocol implementation if the team cannot yet demonstrate why a procedure was trusted and how it is stopped when wrong.

---

# 14. Decisions to settle before implementation

The following questions should be resolved through short architecture decision records rather than silently decided inside individual pull requests. The first 30 days in section 13 apply to Workstream A when it starts, after G and H.

1. **Evidence policy:** What is the minimum evidence for each procedure class, and how is independence defined?
2. **Risk taxonomy:** Which operations are read, proposal or action, and who owns the classification of tools?
3. **Procedure invalidation:** Which configuration, documentation and connector changes invalidate a procedure?
4. **Storage boundaries:** Which data belongs in Mnesia, local rolling buffers, files or an external time-series store?
5. **Connector lifecycle:** Which OTP process supervises a connector, subscription and point state?
6. **Policy language:** Is the initial per-tag policy expressed in validated configuration, a restricted expression language or typed Erlang terms?
7. **Formal proof boundary:** Which invariants are machine-checked, and which remain operational or hardware responsibilities?
8. **Offline semantics:** What is queued, dropped or marked unavailable during model outage?
9. **Fleet data governance:** Which evidence can leave a node or site, and under what consent and retention rules?
10. **Supported product boundary:** Which OS, deployment mode, protocol features and inference endpoints are supported in the first external release?

---

# 15. Final recommendation

The project should resist the temptation to prove its ambition by adding more types of agents, more protocols or more orchestration features. Its strongest idea is narrower and more valuable: **a long-lived owner agent can turn validated experience into cheaper routine behaviour while keeping authority and accountability explicit.**

The implementation order should protect that idea:

- First, prove that procedures earn trust from meaningful evidence and lose trust when contradicted.
- Second, prove that the runtime can observe and explain its own decisions.
- Third, prove the architecture against one real industrial telemetry path.
- Fourth, introduce actions only behind deterministic policy, approval and safety controls.
- Finally, let compatible assets share candidate knowledge without sharing authority.

A successful 12-month result is not “eAgent supports every industrial protocol.” It is a reproducible deployment where one industrial owner agent monitors a real asset, detects and explains abnormal conditions, handles model outages, safely reuses validated routines, and cannot act outside its authorized envelope.

That would be a credible foundation for fleet-scale owner agents and a substantially stronger product story than a broad feature checklist.

---

# References and evidence basis

The following public repository materials informed the baseline statements. Proposed requirements and sequencing in this document are recommendations, not claims that these features are already implemented.

1. eAgent repository and README: <https://github.com/quanterall/eagent>
2. STEM pipeline and procedure lifecycle: <https://github.com/quanterall/eagent/blob/main/docs/STEM.md>
3. Fast-path implementation and safety comments: <https://github.com/quanterall/eagent/blob/main/apps/agents/src/fast_path.erl>
4. Procedure store: <https://github.com/quanterall/eagent/blob/main/apps/agents/src/procedure_store.erl>
5. Benchmark methodology and limitations: <https://github.com/quanterall/eagent/blob/main/docs/BENCHMARK.md>
6. FVLLMP architecture context: <https://github.com/quanterall/eagent/blob/main/docs/FVLLMP.md>

**Review date:** 2 December 2026. Re-check the repository and code before turning this proposal into committed tickets; the public `main` branch may change after this document's preparation.
