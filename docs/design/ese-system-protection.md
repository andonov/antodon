<!--
SPDX-FileCopyrightText: 2026 The Antodon authors
SPDX-License-Identifier: Apache-2.0
-->
# Protecting larger systems with eSE

Today one Antodon protects one host: it sees what that host logs and blocks
in that host's firewall. A real system is many hosts and services that
depend on each other (web, databases, VPN, DNS, workstations, containers),
often over several sites. An attacker uses that: one address tries 30
hosts a little each, a foothold on one host moves to the next, and a
campaign blocked on one host goes on against the others.

eSE, the eagent Swarm Engine (vendored in `apps/ese`, 0.7.0), is built for
exactly this shape: many entities, each with an owner that keeps its state
and decides about it, under a hierarchy of managers, with a safety validator
on every action. This document maps Antodon's protection onto it. It is a
design, not yet built. Everything here is Erlang, like eSE and the node.

## What eSE gives, and what each part becomes

| eSE | In a protected system |
|---|---|
| **Entity**, with its owner (`ese_owner`) | One protected asset: a host, a service on it, a container, a network segment. The owner keeps its security state (posture, open findings, active blocks, whether it is held) and is the only one who changes it. |
| Owner's **versioned, idempotent, deadline-bound commands**, fenced by the manager's epoch | Responses across many hosts (block, unblock, hold, release) that are never applied twice, never applied late, and never applied from a stale controller after a failover. Today's single-host respond needs none of this; a fleet does. |
| **Lifecycle** active / degraded / safe hold; essential commands still accepted in hold | A host under attack is held: automation stops on it, unblocking and investigating still work. This is today's kill switch, per asset and per group. |
| **Safety Validator** (`ese_safety`) and the domain's **rules** (`ese_rules`) | Fleet-wide never-block rules: never block an address any host's owner reaches the system from; never hold more than a set share of a service's hosts at once; never block a range that a proxy, a partner or a monitoring service uses. Every actuation passes it, whoever asked. |
| **Managers** (`ese_mgr`): goals down with a fan-out limit, aggregates up, incidents with an analysis | The hierarchy service → site → system. Up: every host's attackers, findings and blocks, aggregated. Down: "block 198.19.203.0/24 on every internet-facing host", "hold the database tier", answered once per entity. |
| **Cluster / group agents**; members depend on them | A service's hosts form a cluster (the 10 web servers); the database tier is a dependency of the web tier. A finding on a database raises the risk on its dependents. |
| **Procedures** (`ese_procedures`): candidate → shadow → canary → active, with approvals and evidence | Rolling out a new detection rule or response across the system: shadow first (it only reports what it would have done), then a canary (a few hosts act), then everywhere. Each step is approved with its evidence: what it would have blocked, false positives. |
| **Model budget** per level (`ese_model`, 0.7.0: the domain's levels) | No model per host (Antodon's prepared explanations); a few calls a minute at cluster level, for an incident's analysis; with a no-model path always. |
| **Full eagent owners** (`ese_eagent`) | The critical assets get an eagent owner agent with approvals, as Antodon's components do today. The many get light owners: one Erlang process each, a million on one node. |
| **One clock**, deterministic runs (`ese_clock`, `ese_stepper`) | A digital twin: the customer's system simulated under attack, before deploying and before changing a policy (`apps/psim` is the first step). |

## What it sees that one host cannot

The point of the hierarchy is detection and response across hosts. These
are the managers' aggregates:

1. **One attacker, many hosts.** An address with a few failures on each of
   20 hosts never crosses a per-host threshold. The cluster manager counts
   across its members: the same address on 3 or more hosts within the hour
   is an attack on the system, and is blocked on all of them.
2. **Coordinated campaigns, system-wide.** `detect_campaign` (shared
   password lists, one network, several services, surges) runs at cluster
   and system level over the members' attempts, not only on one host's. A
   botnet spreading over hosts and services is one campaign.
3. **Block once, everywhere.** When one host blocks a confirmed attacker,
   the manager proposes the block to its siblings as a goal: the attacker's
   next target is already closed. The Safety Validator still decides per
   host.
4. **Lateral movement.** The dependency graph says who talks to whom (web →
   database, not workstation → database). A new connection between assets
   that do not depend on each other, or a login from one internal host to
   another that never happened before, is a finding on both. A compromise
   on one asset raises the alert level of its dependents (their owners
   judge their metrics more strictly).
5. **The weakest member.** Aggregates of posture up the hierarchy: the
   cluster knows which member has no firewall, an outdated package, a
   changed `authorized_keys` (the integrity checks). Goals can bring a
   member back to the cluster's baseline, through approvals.
6. **Blast radius before acting.** Holding or isolating an asset is checked
   against its dependents: holding the only database server holds every
   web server too. The rules know the graph.

## How it fits with today's node

- **Each host keeps its Antodon node** as now: its collectors, detection,
  helper and blocks. Nothing on a host depends on the fleet to protect it.
- **A system controller** (`antodon_system`, a new Erlang app on eSE) runs
  where the operator chooses: one of the hosts, or a host of its own. Each
  protected asset is an entity in it. A host's light owner mirrors the
  host: the node sends its attackers, findings, blocks and posture, and
  takes goals back. This runs over the node's API (HTTPS, a client token
  scoped to that host) or Erlang distribution over the VPN.
- **The controller never reaches into a host.** A goal becomes a request
  on that host's node (`respond:request/1`), so the host's own policy,
  never-block list, proxy list, lock-out protection and guard still apply.
  Like today, the helper on each host is the only part that changes the
  system.
- **If the controller is down,** every host goes on protecting itself; the
  fleet-wide aggregates and goals pause. With managers' epochs, a
  controller that comes back cannot replay old goals.

## The digital twin

`apps/psim` already models a heterogeneous site (firewalls, web, mail,
databases, VPN, DNS, workstations) on eSE and measures protection: at
enterprise scale, 4 components compromised with protection against 92
without (unchanged on eSE 0.7.0). Two steps make it a twin of a real
system:
- **The real detectors in the simulation.** psim models protection with
  its own rules, so it does not know the slow brute force or the campaigns
  (its `slow_brute` campaign: 2 reached, 0 blocked). `detect_campaign`'s
  algorithms are pure (`add/4`, `evaluate/2`), and so are the rules' Sigma
  matching and correlations. The simulation should run them, so a change in
  Antodon is measured before it ships.
- **The customer's system as input.** The asset list, the dependency graph
  and the exposure come from the system controller's inventory. Then
  "what if" has an answer: how many hosts a campaign reaches under policy X,
  how long until it is blocked everywhere, what holding a tier would cost.

## Order of work

1. **psim runs Antodon's real detection** (the pure modules), so the twin
   measures what ships. Small; no new runtime part. Done (December 2026):
   `psim_antodon`, `detect_engine`; results in `docs/sim/protection-sim.md`.
2. **The system controller, light owners only:** hosts report attackers
   and blocks; cross-host attacker detection (1) and block-once-everywhere
   (3) as goals through each host's respond. Shadow mode first: it only
   reports what it would have done. Done (December 2026), as plain OTP for
   now (`apps/fleet`, `docs/fleet.md`): one controller, no failover yet, so
   eSE's epochs are not needed. psim's coordinator runs the same decisions.
3. **System-wide campaigns** (2) and **procedures** for rolling out rules:
   shadow → canary → active. Done (December 2026): the fleet runs
   `detect_campaign` over every host's attempts; a rule's stage per host
   (`detect_stage`: shadow records what it would do) and the fleet's
   rollouts (`docs/fleet.md`). Not on eSE's procedures yet: one controller,
   the owner's call at each step; eSE's evidence gates come with step 5.
4. **The dependency graph:** lateral movement (4), blast radius in the
   rules (6), posture baselines (5). Lateral movement and blast radius done
   (December 2026): `fleet_graph`, `detect_flows` (`docs/fleet.md`).
   Posture baselines done (December 2026): each host against its own
   accepted configuration, each tier's members against each other
   (`apps/posture`, `docs/posture.md`). Holds done: a component or a host
   (`respond_guard`), an asset or a tier from the fleet, with the assets
   that depend on them. Raising the dependents' alert level (stricter
   thresholds while a dependency is in an incident) is left for step 5,
   where an owner agent can judge it.
5. **Full eagent owners** for critical assets, with approvals, as today.
   Done (December 2026): `fleet_owner`; an asset marked critical gets an
   instance on the controller that judges its signals (a dependency in an
   incident among them: the dependents' alert level) and proposes actions as
   approvals (`docs/fleet.md`). Not on eSE's runtime yet: one controller.

The first host to protect beyond the first one makes step 2 testable on real
traffic: two hosts already show the cross-host attacker.
