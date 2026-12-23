# learn

eAgent's learning layer (a port of agentlearn): it traces every request to
an instance, scores the runs from their outcomes, and turns what failed or
worked into rules that are added to later requests. It runs in the same
node as the agents app (`run.sh`); built and tested from the top level
(`make test`).

## How eAgent uses it

`learn_profile_runner` is the entry point (`eagent_chat` calls it when the
learn application runs):

- a request answered by a learned procedure is traced as a fast run, so its
  outcome counts towards the procedure's maturity (`fast_path`);
- anything else goes to the instance's agent with the learned rules added
  to the message (`learn_engine:trace_call/4`), traced with the device id;
- `learn_metrics_signal` scores a run from the target's metrics after it
  (range goals from the profile's `min`/`max`, or per run `metric_goals`):
  the run is *pending* until `settle_ms` (60 s) have passed and is compared
  against `baseline_ms` (5 min) before it; `learn_deferred` finishes pending
  runs. Feedback (`/feedback`) settles a run at once;
- once `profile_learn_threshold` (10) runs are scored, a learn cycle
  analyses the failures (`learn_vllm_analyzer`), validates candidate rules
  (`learn_human_validator`: auto-approves while there are fewer than 5
  evaluation cases, then `learn_statistical_validator`'s A/B test) and
  promotes them; `learn_kstore_injector` selects the rules for a request.

The engine is registered as `learn_profile_engine`, started on first use
under `learn_sup`. Its model: `learn_llm_cfg` (`AGENTLEARN_LLM_*`, else
`VLLM_*` and `LLM_MODEL`).

## State

`learn_kstore` keeps traces, evaluation cases and runs, and the rules
(knowledge) in ETS, persisted through the agents app's `ets_snapshot`: in
eAgent's Mnesia store when it runs (`AGENTS_DB_DIR`), else as files in
`AGENTLEARN_DATA_DIR`. Rules stay in the node; `learn_kb_index` indexes them
in the local vector store, tagged with the instances they came from.

- **A rule is promoted only once it's kept.** If the snapshot can't be
  written, the store answers `{error, {unsaved, Why}}`, the learning report
  counts it as `candidates_unsaved` (not promoted), the rule stays in
  memory, and the snapshot is tried again every minute
  (`learn_kstore:status/1`: `unsaved_since`).
- **Searches filter inside the ranking:** by status and, for a request of
  an instance, by the rules that instance may be offered. Other instances'
  rules never take a place among the results.
- **The mem0 backend was removed** on 20 December 2026: it was unused, it
  needed a Python service, and it lost writes silently.
- **The write protocol is proved in Lean** (`proofs/kstore_protocol.lean`): a
  write answered ok is saved, and `unsaved` is reported exactly when some write
  isn't. `learn_kstore_protocol` is the model in Erlang, which the store
  follows; its conformance is tested, not proved (`proofs/README.md`).

## The archive

The store keeps the latest 2,000 traces, for the learning cycle.
`learn_archive` keeps **every run with an outcome**, successes included, for
the agent's lifetime: one JSON line per run, a file per day (UTC).
- **Where:** `AGENTLEARN_ARCHIVE_DIR`, else `<AGENTLEARN_DATA_DIR>/archive`,
  else `<AGENTS_DATA_DIR>/learn_archive`.
- **Size:** at most `AGENTLEARN_ARCHIVE_MAX_MB` (1024); past that, the oldest
  days are removed.
- **Reading:** `learn_archive:list/1`, or `GET /api/learning/archive`, by
  `instance`, `outcome`, `since`, `until` (ms) and `limit`, newest first;
  `?stats=1` gives its size. Each node answers for its own runs.
- **A line holds:** the trace id, instance, time, outcome and score, the
  steps and tools used, the rules injected, the cost, and the first 2,000
  characters of the input and output.

## Modules

| Module | What |
|---|---|
| `learn`, `learn_app`, `learn_sup` | API, application, supervisor |
| `learn_engine` | traces, learn cycles, promotion (gen_server; in-flight traces in ETS) |
| `learn_store`, `learn_kstore`, `learn_kstore_protocol` | the store, and its write protocol |
| `learn_archive` | the episodic archive: every run with an outcome |
| `learn_profile_runner` | eAgent's runs (above) |
| `learn_tracer`, `learn_signal`, `learn_analyzer`, `learn_validator`, `learn_injector` | the plug-in behaviours |
| `learn_generic_llm_tracer` | tracer (default) |
| `learn_metrics_signal`, `learn_vllm_judge` | outcome from metrics; a model's judgement for runs without a device (`metrics_signal_fallback`) |
| `learn_vllm_analyzer` | failure analysis by the local model |
| `learn_human_validator`, `learn_statistical_validator` | validation of candidate rules |
| `learn_kstore_injector`, `learn_kb_index` | selecting rules for a request |
| `learn_deferred`, `learn_evaluator` | pending runs; evaluation runs |
| `learn_llm`, `learn_llm_cfg`, `learn_utils` | model client and helpers |

Each plug-in is a behaviour: another module can be given in
`#engine_config{}` (`tracer_mod`, `signal_mod`, `analyzer_mod`,
`validator_mod`, `injector_mod`).

## Tests

`make test` runs its eunit tests and the Common Test suites
`learn_kstore_SUITE` and `learn_engine_SUITE` (no services needed).
