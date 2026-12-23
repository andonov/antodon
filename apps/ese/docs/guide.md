# Writing a domain for eSE

A domain tells eSE what its entities are. It implements two behaviours, `ese_entity` and `ese_rules`, and starts
eSE under its own application. Everything else is eSE's:
- the owners, and the commands with their idempotency;
- the Safety Validator's generic checks;
- the clock and the managers;
- recovery and procedures.

The tests' entity ([test/ese_test_entity.erl](../test/ese_test_entity.erl), [test/ese_test_rules.erl](../test/ese_test_rules.erl)) is a
complete, small domain to start from. The first real one, simulated satellites, is in
[satellite-swarm-eagents](https://github.com/quanterall/satellite-swarm-eagents) (`sat_entity`, `sat_rules`).

## `ese_entity`: what an entity is

The owner keeps the domain's state as an opaque term `D`. `Ctx` is
`#{id, version, epoch, sim_ns, lifecycle, objective, cluster_mgr}`, the owner's view when a callback is made.

| Callback | What the domain decides |
|---|---|
| `init(Spec)` | its state from its spec (the owner takes `id`, `sim_ns`, `cluster_mgr`, `manager_epoch` from it) |
| `telemetry(Sample, D)` | a sensor sample applied (the owner has checked its time: an older sample is ignored) |
| `fault(Fault, D)` | a fault injected, for tests and scenarios |
| `limits(D)`, `severity(Key)` | which alerts its limits raise now (any alert makes it degraded), and how severe each is |
| `valid(D)` | whether its critical state is valid; not valid puts it in safe hold, and a resume does not lift it |
| `actions()` | the command types that actuate; each passes the Safety Validator |
| `validator_state(D)` | what the Safety Validator decides on (eSE adds the version, epoch, lifecycle, times) |
| `start_action(Verdict, Type, Payload, Ctx, D)` | the one place an approved actuation starts |
| `hold(D)` | what safe hold stops |
| `advance(Ctx, ToNs, D)` | its state at the next step: `{Status, D1}`, or `{failed, Why}` (nothing committed, safe hold) |
| `step_actions(Ctx, D)` | after a step, the actions its procedures propose (each through the Safety Validator) |
| `report(Ctx, D)` | its fields in the summary its manager aggregates |
| `summary(D)`, `physics_state(D)` | its part of the status and the physical state views |
| `limit_defaults()` | its limits' defaults (eSE adds `max_active_alerts`; the app env `limits` overrides) |
| `aggregate0()`, `aggregate_merge(A, B)` | its fields in the managers' aggregates: their empty value, two merged |
| `cluster_goal(Goal, Latest)` | a goal as a cluster passes it to its entities, given the cluster's latest aggregate |
| `procedures()` | the procedures installed active at start, when no version of them exists |
| `plural()` | what its entities are called, in texts ("satellites") |
| `action_rejected(Ctx, Action, Reasons, D)` | optional: one of its procedure's actions the Safety Validator refused, and why; its state after it (committed as a new version) |
| `incident_prompt(MgrId, Agg)` | optional: what its cluster manager asks the model when the aggregate first shows degraded or held entities (`Agg`: the counts, the domain's fields, `sim_ns`) |
| `incident_rules(Agg)` | optional: the no-model path's analysis of that aggregate |
| `validator_state(Type, Payload, D)` | optional: what this actuation is decided on, when less than `validator_state/1` will do (the facts it needs, not a whole collection copied into every decision) |
| `validator_route()` | optional: `cluster` (default: a cluster's actuations are decided by one validator shard) or `entity` (each entity's by its own: for entities that decide nothing together) |
| `unversioned_actions()` | optional: those of its `actions()` that commute (taking items from a stock), which a command may name without an `expected_state_version`; each is decided at the owner's current version |

The commands every entity understands without the domain: `set_goal` (the objective `step_actions/2` sees),
`safe_hold` and `resume`.

A command's outcome carries the Safety Validator's `figures` for an actuation, as its domain's `checks/4` gave them
(what it was decided on: a seller's stock, the quantity it holds).

## `ese_rules`: what the Safety Validator checks

eSE's validator decides in this order:
1. an expired command is cancelled;
2. an entity in safe hold is not actuated;
3. a stale state version, an obsolete manager epoch or one of the domain's rejections is rejected;
4. stale telemetry (the policy's `telemetry_max_age_s`) defers the decision until a fresher sample.

The domain gives:

| Callback | What |
|---|---|
| `default_policy()` | its policy, with a `version` (eSE adds `telemetry_max_age_s`, `deferred_max_pending`, `deferred_max_age_s`; the app env `safety_policy` overrides) |
| `schema(Request, Policy)` | `{ok, Args}` for a well-formed actuation, or `{error, ReasonCodes}` |
| `checks(Request, State, Args, Policy)` | `{ReasonCodes, Figures}`: what it rejects, in a fixed order, and the figures the decision was made on |
| `violations()` | the reason codes that are safety violations when a procedure's action causes them (the procedure's version is disabled) |

A rule is a pure function of the request, the state snapshot and the policy: the same inputs give the same decision
on every run and node. The request and verdict call the entity's id `sat_id`, a name from eSE's first domain that
eSE keeps for now.

## `ese_agent`: its eagent owner (optional)

With the app env `agent` set to the domain's module and `eagent_owners` on, each entity can have a full eagent
instance as its owner agent; eagent must be running in the same node.
- **Registering an owner:** `ese_eagent:attach(Spec)` registers the entity's owner.
- **Registering a group:** `ese_eagent:attach_group(Id, #{name, description, instructions})` registers a cluster's
  or a formation's.
- **Readings:** after every step eSE records the domain's readings into eagent.

| Callback | What |
|---|---|
| `profile(Spec)` | the domain's part of the owner's profile: `owner_of` (named in the instructions), `name`, `description`, `metrics` (eagent's form, with normal ranges), `manual` (the entity's operating manual, given only with the device API), `depends_on` (besides its cluster) |
| `readings(Ctx, D)` | its readings after a step, `#{binary() => number()}` |
| `api_command(Id, Json, Status)` | a command from its agent through the device API, other than `safe_hold` and `resume`: `{command, Type, Payload}`, `{reply, Code, Body}` or `{error, Message}` |

eSE adds to the profile:
- the device API (`eagent_device_api` = base URL; the domain serves `ese_device_api:handle/4` there), with write
  access and the owner who approves (`eagent_owner_name`, default "operator");
- eagent's monitor (`eagent_analyze`);
- the instructions around the domain's text.

## Starting eSE

`ese` is a library application. The domain's application sets eSE's `entity` and `safety_rules` and starts `ese_sup`
under its own tree. Then:
- **Entities:** start them with `ese:start_entity(Spec)` and find them with `ese:whereis(Id)`.
- **A run's clock:** `ese_clock:start_link(#{run_id, step_ns})`, or `ese_run:start_clock/1` under eSE's supervisor. Step it
  with `ese_clock:step(N)`, or run it with `ese_clock:run()`.
- **Managers:** `ese_mgr_sup:start_mgr(#{id, level, parent, children, child_kind => entity | mgr, epoch, fanout_limit})`.

The run's event log belongs to whoever runs the run: it calls `ese_events:init()` and owns the table. Without it,
events are not kept.

## Settings (app env `ese`)

| Key | What | Default |
|---|---|---|
| `entity`, `safety_rules` | the domain's modules | none: required |
| `partitions` | owners are spread over this many partitions (supervisor, stepper, store, validator shard each) | 64 |
| `store_dir` | the owners' store on disk | in memory |
| `store_backend` | with `store_dir`: `dets`, or `wal` (`ese_wal`: the partition's table in memory, each change appended to a log first, one group commit per partition; replayed at start, compacted past `wal_compact_records`, 200,000; `wal_sync` fsyncs each append) | dets |
| `restore_on_start` | with `store_dir`: when the node starts, bring back every entity the store holds | false |
| `snapshot_interval_s` | simulation time between an owner's snapshots | 300 |
| `step_timeout_ms` | how long a step waits for a partition | 30000 |
| `command_horizon_s` | how far ahead a command's deadline may be | 3600 |
| `limits`, `safety_policy` | overrides of the domain's limits and policy | |
| `goal_timeout_ms` | a goal's time at the top; lower levels give up first | 60000 |
| `goal_timeout_factors` | each manager level's share of that time, the domain's levels (`#{Level => Factor}`); a level not named takes the whole | `#{cluster => 0.7}` |
| `metrics`, `metrics_*` | eSE's metrics sampler | on |
| `model_*` | the model budget per level (`model_budget`, `#{Level => #{per_sim_minute, concurrent, queue}}`: the levels are the domain's; eSE's defaults are `entity`, no model, and `cluster`, 60 a simulated minute, 4 at once, 200 waiting; a level not named has no budget) and the model: `model_backend` `{fake, DelayMs}`, or `{module, M}`, the domain's own (`M:model_call(Request) -> {Answer, ModelName}`; a crash takes the no-model path) | `{fake, 1000}` |
| `agent` | the domain's `ese_agent` module | none: light owners only |
| `eagent_owners`, `eagent_device_api`, `eagent_owner_name`, `eagent_analyze` | eagent owners: on, the device API's base URL, the approving owner, model analysis of alerts | off, none, "operator", true |

