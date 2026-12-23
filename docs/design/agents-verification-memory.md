# eAgent: one agent model, a verification contract, and a memory abstraction

**Status: proposal for discussion, December 2026.** It extends eAgent's architecture and replaces nothing. It answers
a review of eAgent's direction and the Fast Weight External Memory paper (FWEM: Yuan, Wang, Benti,
[arXiv 2612.27029](https://arxiv.org/abs/2612.27029)).

## 0. Principles

These four are architectural constraints, not preferences:

1. **One agent model.** A device owner, a product owner, a coding agent and a research agent are configurations of
   the same agent: identity, role, capabilities, policies and contracts. They are not separate platforms.
2. **Erlang/OTP is the foundation.** Lifecycle, supervision, concurrency, distribution, recursive coordination,
   learning orchestration and memory ownership stay in Erlang.
3. **Rust (or another language) only as a supervised specialist,** where Erlang is demonstrably less effective: GPU
   memory, tensor kernels, cryptography. Erlang owns its lifecycle and decides how its results are used.
   - **Precedent:** Averato's key process (`averato-pq-keyd`), an external process eAgent supervises.
4. **Lean 4 for what has a mathematical specification.** Such operations get machine-checked specifications and
   proofs, not only tests. This applies to eAgent's own development and learning too, not only to what its agents
   produce.

**What eAgent already has:**
- **Roles as configuration:** profiles, plus the extension points (`eagent_ext`, 0.6.0) through which a domain brings
  its tools, approval kinds, profile sections, routes and processes.
- **Formal checks:** `formal_check`, a tool reaching lean-check (github.com/quanterall/erlang-lean4: a supervised
  pool of Lean REPL workers with Mathlib).
- **Learning:** the `learn` app traces runs, judges outcomes and keeps procedures as candidate, active or rejected.
  eSE adds tested-in-simulation and canary stages.
- **Memory:** the vector store (`vecstore`), the knowledge store (`learn_kstore`), an instance's own
  versioned documents (`eagent_docs`) and knowledge triples.

## 1. The general agent model

An agent is a **profile** run by the same runtime. The profile already holds most of the parts. Section 1 names them,
and the parts not yet there.

| part | today | to add |
|---|---|---|
| identity | `id`, `name`, owner; with Averato, a hybrid key and membership | — |
| purpose, role | `description`, `instructions`, `kind` | `role`: a named template (device owner, product owner, coding agent, …) setting defaults for the rest |
| capabilities | `tools`, MCP tools, a domain's extension tools | capability sets per role |
| permissions | `api_access`, the approvals' kinds and approvers, grants (Averato) | one permission view across them |
| responsibilities | `depends_on`, `consults`, what the monitor watches | — |
| knowledge scope | `docs_domain`, the knowledge base | — |
| **memory policy** | implicit | **new** (section 3) |
| learning policy | the procedures' thresholds | per agent |
| **verification policy** | none | **new** (section 2) |
| delegation policy | `ask_owner`, `call_agent` (agent network), L2's managers | depth and resource limits |
| resource constraints | rate limits, `max_tool_rounds`, the model budget (eSE) | per agent |

**Step 1** is `role` and the two new policies as profile sections, checked as all sections are. No change to the
runtime.

## 2. The verification contract between Erlang and Lean 4

### 2.1 An obligation and its verdict

An agent, or the program around it, submits an **obligation**. Its fields:
- **kind:** one of the categories below;
- **statement:** Lean source, a theorem and its proof;
- **subject:** what it is about, as a hash of the exact action, result or procedure;
- **context:** the agent, and the task or step.

lean-check returns a **verdict:** status (valid, invalid, error), the theorems proved, **the axioms used** (so that
`sorry` or an unexpected axiom is visible), errors, and time.

eAgent keeps **the record:** obligation, verdict, and the subject's hash, linked. **A claim of correctness counts
only with such a record**, never as text.

### 2.2 What must be verified

A verification policy names the kinds of operation that need a verified record before they count:

| kind | obligation |
|---|---|
| mathematical result | the result meets its specification |
| resource allocation, scheduling | capacity and the constraints hold |
| state transition | the transition is allowed; invariants hold |
| delegation, recursive creation | authority, depth and resources stay bounded |
| financial arithmetic | exact arithmetic and the accounting invariants |
| learned procedure | its preconditions, postconditions and safety properties |
| code transformation | the properties it must preserve |

**Where no meaningful specification exists, the operation is marked "not formally specified"**, never "verified".

### 2.3 Levels of assurance

**Today, lean-check gives level 1 only.** It does not prove the Erlang or Rust that produced a result. Every record
says which level it has.

| level | what is established |
|---|---|
| 1. result | the computed result meets its specification (a certificate, checked) |
| 2. algorithm | the algorithm implements its specification |
| 3. implementation | the program refines the verified algorithm (e.g. erlang-lean4's planned in-process verified kernels) |
| 4. system | the composition keeps its stated properties |

### 2.4 Where the contract plugs into eAgent

- **Actions.** An approval kind may require a verified record before `approved/1` runs. Through the `approval_kinds`
  extension point, no core change is needed.
- **Learning.** A procedure whose policy has a specification is promoted from candidate to active only with a valid
  record. Formal evidence becomes one more promotion requirement, beside the empirical evidence the procedure
  lifecycle already asks for.
- **Development.** L2 already turns a card's cases into checked tests. A case with a mathematical claim can carry a
  Lean obligation as well. (The `math-via-PQCF` rule: basic mathematics comes from PQCF's verified library.)

## 3. The memory abstraction

### 3.1 One interface, three kinds of backend

A memory manager, in Erlang, owns each agent's memory and its policy, behind one behaviour:

```erlang
-callback write(AgentId, Item, Meta) -> {ok, Ref} | {error, term()}.
-callback recall(AgentId, Query, Opts) -> {ok, [#{item, provenance, confidence}]} | {error, term()}.
-callback checkpoint(AgentId) -> {ok, Version} | {error, term()}.
-callback reset(AgentId, Version) -> ok | {error, term()}.
```

| kind | what it holds | backends |
|---|---|---|
| explicit | exact records: documents, specifications, decisions, contracts, audit verdicts | `eagent_docs`, the knowledge store, triples |
| episodic | what happened: runs, attempts, failures, evidence | runs and events; L2's task records and audit verdicts |
| neural | associative recall of experience | none yet; a candidate is FWEM (3.3) |

**Recall always carries provenance.** A recalled experience leads to the record it came from, and an agent acts on
the record, not on the recollection. **A verified capability is the reusable unit, not a conversational memory.**

### 3.2 What is proved, and what is measured

| property | how it is established |
|---|---|
| an update's correctness, structural invariants | Lean |
| state consistency, checkpoints, rollback | Lean |
| isolation: one agent cannot write another's memory | Lean (and the manager's ownership in Erlang) |
| recall quality, usefulness | experiments |
| fewer repeated mistakes, better outcomes | experiments |

### 3.3 FWEM, assessed

The concept explained, and what it would really give eAgent: [fwem.md](fwem.md).

The paper: [arxiv.org/abs/2612.27029](https://arxiv.org/abs/2612.27029)
([PDF](https://arxiv.org/pdf/2612.27029)); the authors' repository:
[github.com/sdkyuanpanda/FWEM](https://github.com/sdkyuanpanda/FWEM).

**What it is.** A 52.4M-parameter MLP's weights serve as memory: about 200 MiB per memory stream in fp32.
- **Writing:** a trained writer turns evicted context into weight updates, with no gradient at inference.
- **Reading:** a reader injects memory tokens into the model's own token stream.

**Its results:** on BABILong at 512K tokens it matches full-context YaRN with under half the GPU memory, and it leads
the constant-memory baselines on 4 of 6 benchmarks.

**Its limits, as the paper states them:**
- interference across hundreds of writes;
- training episodes of about 1M tokens (256 writes);
- weak exact lookup (RULER);
- modest scale;
- long-context QA only: **no agent benchmark**, though 75% of its training data is coding-agent trajectories.

**What decides an integration with eAgent:**
1. **It changes the model; it is not a store.** The reader needs the model's hidden states and writes into its
   decoding, so it cannot sit behind the OpenAI-compatible endpoint eAgent's agents use (vLLM through pearl).
2. **It is trained for one model,** Qwen3.5-4B: its writer, reader and gate are about 290M parameters, plus a LoRA.
   Training took about 521 B200 GPU-hours and a 120B teacher model. eAgent's agents run Qwen3-Coder-Next, and
   retraining for it is out of reach on DGX Sparks.
3. **So the realistic form is a separate recall service:** Qwen3.5-4B with FWEM, one weight file per agent, behind
   the memory manager as a neural backend. Erlang supervises it; the agents' reasoning model is unchanged.
4. **At 200 MiB per agent,** it suits a few agents with long histories (coding, product and team-lead agents), not
   thousands of light owners.
5. **The licence:** the code is AGPL-3.0 (the weights are MIT). It can run only as that separate service, never
   linked into Apache-2.0 eAgent, and changes made while serving it must be published.
6. **It does not replace explicit memory:** exact records stay exact.
7. **Not yet available:** as of 20 December 2026 the repository (github.com/sdkyuanpanda/FWEM) says code and weights
   are "coming soon".

## 4. The plan

| step | what | where |
|---|---|---|
| 1 | `role`, `memory_policy`, `verification_policy` as profile sections | eAgent |
| 2 | the verification contract: obligations, verdicts with axioms, linked records; the approval-kind and procedure-promotion hooks | eAgent + erlang-lean4 |
| 3 | the memory behaviour, with the explicit and episodic backends eAgent already has | eAgent |
| 4 | **the evaluation baseline:** repeated-mistake rate and outcome per agent role, measured on L2's trial rounds (e.g. the `mlp` goal's rounds 7d–7j, each of which hit a mistake an earlier round or agent had already made) | L2 + eAgent |
| 5 | FWEM, once released: the recall service on Qwen3.5-4B, measured against step 4's baseline | a service beside eAgent |

**Decisions for the owner:**
1. **the roles:** which come first, and their capability sets;
2. **the verification policy:** which kinds of operation require a record from the start;
3. **FWEM:** whether to wait for the authors' release or prototype from the paper; and the AGPL service boundary.

## References

- Yuan, Wang, Benti. *Fast Weight External Memory* (FWEM). arXiv 2612.27029, December 2026.
  [arxiv.org/abs/2612.27029](https://arxiv.org/abs/2612.27029), [PDF](https://arxiv.org/pdf/2612.27029).
- The authors' repository (code and weights announced, not yet released as of 20 December 2026):
  [github.com/sdkyuanpanda/FWEM](https://github.com/sdkyuanpanda/FWEM).
