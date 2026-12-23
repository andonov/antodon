<!--
SPDX-FileCopyrightText: 2026 The Antodon authors
SPDX-License-Identifier: Apache-2.0
-->
# Several hosts: the fleet controller

Each Antodon node protects its own host. The fleet controller sees several
at once, and blocks on all of them what no single one would block, or would
block only after the attacker reached it:

| Why | When |
|---|---|
| `blocked_elsewhere` | a host blocked the address (its own detection): the others block it too, before it reaches them |
| `evidence` | attack-grade evidence on 2 hosts or more (a closed port probed, a web attack path), each under that host's own thresholds |
| `spread_logins` | failed logins (SSH, mail, web, a VPN packet without the key) on 3 hosts or more, with 5 user names or more (a spray), or 100 attempts or more in the hour (a brute force spread over the servers) |

A user mistyping their own name on many servers is not an attacker: in the
simulation, users reach 30 attempts on 15 servers in an hour.

And the coordinated campaigns (`detect_campaign`: one password or path
list, one network, several kinds of attack) over every host's attempts
together, when their members were seen on 2 hosts or more (each host finds
its own): 5 addresses trying one password list, each on its own server; 8
scanners of one /24 spread over the servers (the range is blocked at once).
Two differences from a host's own campaigns, both found in the simulation:
- failed logins count as on the one host with the most, not summed over the
  hosts (a user's typos on 15 servers add up past an attacker's 10);
- a network's members need a probe or an attack path, not login volume (an
  office's users, each mistyping 10 times on a different server, look like
  4 attackers of one /24 over the fleet, never on one host).

Surges are not looked for across hosts: they need two hours of history per
kind, more than the reports carry.

## How it works

- **Every node** answers `GET /api/v1/system/report`: its attackers of the
  last hour (what each tried, how often, which user names) and the addresses
  it blocked. It takes `POST /api/v1/system/goal` (`{ip, ttl_s, reason}`): a
  block request of origin `system`, decided by that node as its own
  detections are (its policy, guard, never-block list, proxies, lock-out
  protection). A proxy's address is refused.
- **The controller** (`fleet_ctl`, on one of the nodes or a host of its own)
  asks every member every 30 seconds, decides (`fleet:decide/2`, pure), and
  sends each goal once to each member that has not blocked the address.
- **A member down** is shown as down; its last report counts for an hour.
  Without the controller every host goes on protecting itself.

## Turning it on

In the controller node's `sys.config`, app `fleet`:

```erlang
{fleet, [
  {members, [#{name => <<"gw">>,  url => "https://10.0.1.1:9440", token_file => "/etc/antodon/fleet/gw.token"},
             #{name => <<"web">>, url => "https://10.0.1.2:9440", token_file => "/etc/antodon/fleet/web.token"}]},
  {mode, shadow}      %% shadow: it only records what it would do; act: it sends the goals
]}
```

Start in `shadow` and read `GET /api/v1/fleet` (members, the last round, the
decisions with their reasons) on real traffic before `act`.

## The system's graph: lateral movement and blast radius

The controller knows the system's assets and who may talk to whom from
`/etc/antodon/fleet/graph.json` (read every round; without it these checks
are off):

```json
{"assets":  [{"name": "gw",   "addresses": ["10.0.1.1"], "tier": "edge"},
             {"name": "web1", "addresses": ["10.0.1.11"], "tier": "web"},
             {"name": "db1",  "addresses": ["10.0.2.32/28"], "tier": "db"},
             {"name": "admin", "addresses": ["10.0.9.5"]}],
 "depends": [{"from": "gw",    "to": "web", "ports": [80, 443]},
             {"from": "web",   "to": "db",  "ports": [5432]},
             {"from": "admin", "to": "*",   "ports": [22]}]}
```

A dependency's `from` and `to` are an asset, a tier or `*`; without
`ports`, any port. The fleet's members are the assets of the same name.

- **What the hosts see.** Each node keeps, for 24 hours, its connections
  with internal addresses (private, CGNAT, ULA): logins from them (SSH's
  "Accepted") and new outbound connections to them (`collect_sockets`).
  Its report carries them.
- **Lateral movement.** A connection between two assets the graph does not
  allow (web1 logging into db1 over SSH; a web server to another) is a
  finding on the controller's firewall component, once per (from, to,
  port). A compromised host moving on looks like this; so does a dependency
  missing from the graph.
- **Blast radius.** The fleet never blocks by itself an address of an asset
  others depend on (blocking the database cuts every web server): the
  decision says it waits for the owner, and who depends on it. Access for
  maintenance (`*`, an admin's SSH) is not a dependency.
- **Writing the graph.** `GET /api/v1/fleet/graph` shows the graph in use,
  why it is not (its error), the addresses the hosts talk to that are no
  asset, and the dependencies seen between assets (`suggest`): list the
  assets first, run a few days, then review the suggestion and save it.

- **The weakest member.** Each tier's members are compared on what
  should be alike (SSH's settings, automatic updates, the kernel's network
  settings; `docs/posture.md`): one weaker than its tier's majority is a
  finding, cleared once it is not.

## Holding an asset or a tier

```sh
curl -H "Authorization: Bearer $T" -d '{"target":"db","reason":"incident on the database"}' \
     https://controller:9440/api/v1/fleet/hold          # /api/v1/fleet/release to end it
```

Each member that is that asset, or of that tier, is held whole: its
automatic actions wait for its owner (`antodon hold all` on it); the
owner's own actions run. The answer lists the assets that depend on the
held ones (the graph): their automation is unchanged, but an incident on
the held ones reaches them first. Audited (`fleet.hold`, `fleet.release`).

## Critical assets: an owner agent each

An asset marked `"critical": true` in the graph gets an eAgent instance on
the controller, `asset-<name>` (the node's owner is its owner; it depends on
the critical assets it depends on). Every round:

- **Its signals:** its host's high and critical findings and its
  configuration's drift from severity 3 (each member's report); unexpected
  connections to or from it; its being weaker than its tier; **a dependency
  in an incident** (a critical finding or an unexpected connection on an
  asset it depends on raises its alert level). Each new one is raised once on
  its instance, cleared when gone.
- **Judged:** the asset's agent gets the new signals and its place in the
  graph, and says what it makes of them (kept with the owner's status,
  `GET /api/v1/fleet`: `owners`). It may propose an action with
  `asset_action`: hold or release an asset or a tier, block or unblock an
  address on every host.
- **Approved by you:** a proposal is an approval (kind `fleet`), in the
  Messenger chat and on the console. Nothing runs until you approve; then
  the controller carries it out, and each host's own policy and guard
  decide a block. Audited (`fleet.owner_action`).

The owner's chat gets the asset instances' notifications with
`notify_for: ["*"]` (`antodon messenger pair` asks for it;
`antodon messenger all <id>` for a phone paired before).

## Rolling a rule out

A new detection rule, or a changed one, goes over the hosts in steps, each
one the owner's call on the controller (audited, `rule.rollout`):

```sh
curl -H "Authorization: Bearer $T" -d '{"rule":"antodon-perimeter-web-login-slow","step":"shadow"}' \
     https://controller:9440/api/v1/fleet/rollout
#   "step":"canary","canary":["web1"]   active on web1, shadow on the others
#   "step":"active"                     active everywhere
```

The controller sets the stage on each member (`POST /api/v1/rules/stage`),
and `GET /api/v1/fleet` shows each rollout with every member's evidence
from its reports: hits, addresses, and how many of those the active rules
blocked anyway (shadow, `docs/blocking-attackers.md`).

## Measured

In the protection simulation (enterprise, 2 hours; each component a host,
`docs/sim/protection-sim.md`): spray blocked everywhere in 150 s (median)
against 2,285 s by each host alone; scans 25 s sooner.
