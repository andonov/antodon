# eagent-swarm-engine

**eSE, the eagent Swarm Engine**: many entities, each with an owner of its own that holds the entity's state and
decides about it, organised under a hierarchy of managers and moved by one simulation clock. What an entity is
comes from a domain module; eSE gives every entity the rest.

eSE manages owners of two kinds:
- **Light owners:** one Erlang process per entity, cheap enough for a million on one node.
- **Full eagent owners:** an [eagent](https://github.com/quanterall/eagent) instance as an entity's owner agent, on
  top of its light owner. The agent watches the entity's readings with eagent's monitor, consults the owners it
  depends on (its cluster's), and acts on the entity through its API, every command held for a person's approval.

eSE was built for, and is measured in, [satellite-swarm-eagents](https://github.com/quanterall/satellite-swarm-eagents),
where its domain is simulated satellites. The measurements, with their limits, are there:
- up to 1,000,000 light owners on one node;
- full eagent owners for up to 20,000 satellites.

This repository is the engine, and it is domain-agnostic: it knows entities, their owners, managers, rules and a
clock, never what an entity is. Each domain is built on it in a repository of its own:
- [satellite-swarm-eagents](https://github.com/quanterall/satellite-swarm-eagents): simulated satellites;
- [commerce-swarm-eagents](https://github.com/averato/commerce-swarm-eagents): selling a product's stock at a
  peak, over x402, A2A and the agentic-commerce protocols (in eSE itself in 0.4.0, its own repository since 0.5.0).

Both kinds of owner are in the engine: the light owner since 0.1.0, and the eagent owner since 0.2.0. In satellite-swarm-eagents, satellites use eSE's eagent owner with
their own profile, readings and commands.

## What every entity gets

- **An owner** (`ese_owner`):
  - a state version that every committed change increments;
  - commands accepted only at the current version, before their deadline, from the current manager epoch;
  - idempotency: a repeated command has no second effect, even after a restart;
  - alerts from its limits, and the lifecycle active / degraded / safe hold, with essential commands still
    accepted in safe hold;
  - snapshots, and recovery after a crash.
- **A Safety Validator** (`ese_safety`): every actuation passes it.
  - eSE checks expiry, safe hold, stale versions and epochs, and defers on stale telemetry.
  - The domain's rules check the rest (`ese_rules`).
- **One clock** (`ese_clock`, `ese_stepper`):
  - integer-nanosecond simulation time and a barrier per partition, so the same parameters give the same run;
  - clock epochs fence out stale steps;
  - ordered events and checkpoints.
- **Managers** (`ese_mgr`):
  - goals go down with a fan-out limit and are answered once per entity;
  - aggregates come up, and incidents open with an analysis.
- **A full eagent owner, when the domain wants one** (`ese_eagent`, `ese_device_api`):
  - eSE registers the entity's owner agent in eagent: the domain's profile part, the device API with write access
    and the owner who approves its commands, eagent's monitor, and its cluster as a dependency;
  - group agents (a cluster, a formation) that members depend on;
  - the entity's readings into eagent after every step, and a count of what eagent refuses;
  - the device API's logic (status, safe hold, resume, the domain's commands), for the domain to serve over
    HTTP. A command reaches the entity only after its owner approves it in eagent, and the Safety Validator
    still decides.
- **Procedures** (`ese_procedures`): candidate → shadow → canary → active, with approvals and evidence.
- **A model budget** (`ese_model`): every model call within a budget, with a path that needs no model.
- **Plus:** the event log (`ese_events`) and metrics (`ese_metrics`).

## Using it

A domain implements two behaviours, and a third for eagent owners:
- `ese_entity`: what an entity is: its state, a step, its limits, its actuations, what safe hold stops.
- `ese_rules`: what its actuations are checked against.
- `ese_agent` (optional): its eagent owner's profile part, its readings, and its commands through the device API.

Its application then starts eSE under its own tree:

```erlang
start(_Type, _Args) ->
    application:set_env(ese, entity, my_entity),
    application:set_env(ese, safety_rules, my_rules),
    application:set_env(ese, agent, my_entity),        %% optional: eagent owners
    ese_sup:start_link().
```

and starts its entities with `ese:start_entity(#{id => Id, ...})`. [docs/guide.md](docs/guide.md) describes every
callback. The tests' entity, a point on a line with fuel ([test/ese_test_entity.erl](test/ese_test_entity.erl)),
is the smallest complete example.

Without a domain eSE refuses to start an entity (`{ese_not_configured, entity}`) instead of assuming one.

## Running the tests

Erlang/OTP 27 and rebar3.

```sh
rebar3 compile
tools/test.sh          # the tests; every run recorded in docs/results/tests.jsonl
rebar3 xref            # calls to functions that do not exist (eagent's device modules ignored)
rebar3 dialyzer        # types
```

CI (`.github/workflows/ci.yml`) runs all four on every push and pull request.

The requirement identifiers in the code's comments (SAT-001, SAFE-005, §12 …) refer to the specification
satellite-swarm-eagents was built to; eSE keeps them so each rule can be traced.

## Licence

Apache-2.0, Copyright 2026 Quanterall. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
