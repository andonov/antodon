<!--
SPDX-FileCopyrightText: 2026 The Antodon authors
SPDX-License-Identifier: Apache-2.0
-->
# Protection simulation on eSE

How many agents can protect a heterogeneous system under attack, and how
well? `apps/psim` simulates it on eSE, the eagent Swarm Engine (`apps/ese`).
Every component of the system is an eSE entity with an owner agent running
Antodon R0's detection and response. Every block passes eSE's Safety
Validator with Antodon's guards. Site managers and the system's manager see
what no single component can.

This is phase 1: **light owners** (one Erlang process per component, with
Antodon's rules and no model). Phase 2 puts full eagent owners on the
critical components (below).

## Antodon's real detection (detection=antodon, the default)

Since December 2026 every simulated component runs what ships, not a model
of it (`psim_antodon`):
- the lines its services would write (sshd, openvpn, nginx's access log,
  the firewall's drop log), through Antodon's own parsers into OCSF events;
- the shipped rules and correlations (`detect_engine`, the same module the
  node's `detect_rules` runs);
- the coordinated-attack detector (`detect_campaign`), with its range blocks.

What a kind logs is what Antodon can see. Mail servers log nothing Antodon
reads yet: an attack on them is measured as undetected, as it would be.
`detection=model` keeps psim's own simplified rules, for comparison.
Legitimate users have the VPN's key, so their wrong passwords are
authentication failures, not the keyless packets a scanner sends.

The enterprise site (462 components, 2 hours, seed 1), both ways:

| | model rules | Antodon's real detection |
|---|---|---|
| compromised | 4 | 5 |
| false blocks | 0 | 0 |
| slow SSH brute force blocked | 0 of 2 | **2 of 2** (the slow brute force rule) |
| spray (mail, VPN, web logins) blocked | 14 of 14 | **2 of 14**: no mail or web login parser; 2 compromised |
| HTTP flood blocked | 10 of 10 | **0 of 10**: no flood rule; web outage 10,800 s against 300 s |
| work for 2 simulated hours | 4.5 s | 33 s (x217 real time) |

What the twin found, and was fixed before shipping:
- **An office's users blocked as a network campaign.** 8 addresses of one
  /24 with a few mistyped passwords each made a "network" campaign, and the
  range was blocked. A network campaign's members now need attack-grade
  evidence: a closed port probed, a web attack path, a keyless VPN packet,
  or 10 failed SSH logons in the hour.
- **Correlation windows that grew without bound.** One source trying for an
  hour kept every one of its times in the slow brute force's span, and each
  new attempt went through all of them. A correlation now keeps what its
  condition needs: the latest N+1 times, or N+1 distinct values.

Then closed, measured the same way (enterprise, 2 hours):

| | before | after |
|---|---|---|
| HTTP flood | not blocked, web down 10,800 s | blocked in 60 s, web down 600 s |
| spray (mail, VPN, web logins) | 2 of 14 blocked | 14 of 14 (mail: 5 accounts in 10 min; web: 20 refused logins in an hour) |
| guard refusals | 804 (the flood's 200 sources used up the hourly budget) | 0: short blocks have their own budget |
| false blocks | 0 | 1: the office NAT, by the slow web login rule (busy offices belong in never-block) |

Also found on the way:
- a user mistyping on SSH and a web login was a "multi-service" attacker;
  that pattern now needs a probe, a web attack path or a keyless VPN packet;
- the VPN scan rule matched any authentication failure on its component (a
  mail login, once mail was read); it now names its service.

Then the fleet controller (`docs/fleet.md`): the coordinator decides as the
live one does, over every component's report.

| | each host alone | with the fleet |
|---|---|---|
| spray, blocked (median) | 2,285 s | 150 s, at every firewall |
| scans, blocked (median) | 90 s | 65 s |
| false blocks | 1 (the office NAT, its server's slow login rule) | the same one, now at the perimeter too |

Two rules it needed before that, found here: a VPN packet without the key is
not evidence (users' stale configs send it to each VPN server); one user's
mistypes add up to 30 in an hour over 15 servers, so a spread brute force
needs 100, or 5 user names.

Campaigns over all the hosts' attempts (design step 3) add nothing measured
here: the simulated spray rotates its account names per source (no shared
list) and comes from unrelated networks; its scanners already probe several
hosts each. Before two fixes they blocked 7 of the office's users (login
volume summed over servers made them "a network"), and that looked like a
35 s spray block: it was the office's /24 the spray did not come from.

Still open: two weak servers fall to the spray in its first 2 minutes.

## Running it

```bash
tools/sim.sh run profile=enterprise scale=1                 # one run, its summary
tools/sim.sh run profile=smb kill_switch=true               # the same with automation off
tools/sim.sh sweep profile=enterprise scales=1,2,4,8,16,32  # capacity
tools/sim.sh run ... json=docs/sim/results/x.json           # keep the report
```

`make`-free and development-only: one Erlang node on this host. The same
seed gives the same run (`psim_test`).

## The model

| Part | Module | What it is |
|---|---|---|
| System | `psim_system` | Sites of components. **smb**: firewall, 2 web, mail, DB, VPN, 3 Linux (1 bastion), DNS, 20 workstations (30). **enterprise**: 2 firewalls, 10 web, 2 mail, 4 DB, 2 VPN, 40 Linux (2 bastions), 2 DNS, 400 workstations (462). One in five components has a weak password, one web server in three a vulnerable application (chosen by the seed) |
| Attacks | `psim_scenario` | Scan (100 sources), brute force (3), slow brute force (1, under the per-minute rule), password spray (40), web exploits (5), flood (200 × 10 req/s), lateral movement from compromised hosts, C2 calls to a known indicator. Legitimate look-alikes: an office NAT, 50 users mistyping, the administrator locked out (never-block network), a signed-in remote worker locked out |
| Component and its owner | `psim_entity` | Traffic in each step, minus its blocks and its site's perimeter. Antodon's rules: 20 failed logins/60 s, 10 accounts/10 min, 3 exploits/60 s, 600 requests/60 s, 20 probes/60 s, a known indicator. A detection proposes a block; weaker signs make the source a suspect reported to the manager |
| Guards | `psim_rules` | eSE's Safety Validator: kill switch, never-block networks, lock-out protection (someone signed in from there), rate guard (30 blocks/hour/component; 1,000 at a firewall), longest block |
| Hierarchy | `psim_run` | A manager per site, the system's manager above. After each step the coordinator blocks a source suspected at 3 or more components at every site's firewall (through the firewall's Safety Validator) |
| Measured | `psim_run` | Per campaign: components reached, detected, blocked (locally or at the perimeter), compromised; time to detect and block. Web outage, C2 contacts, false blocks, guard refusals. Wall time per step, memory per component |

Compromise: a weak component falls when a campaign's events reaching it pass
`crack_after` (400 brute-force tries, 40 accounts, 5 exploits on a vulnerable
web server, 300 lateral tries). A compromised host attacks its site's internal
servers and workstations after 5 minutes and calls its C2 every minute.

## Results (2026-12-19, seed 1, 2 simulated hours, 5 s steps)

### Protected against unprotected

Enterprise site; the same attacks; "unprotected" is the kill switch on
(Antodon detects, nothing is blocked).

| | 1 site (462) protected | 1 site unprotected | 4 sites (1,848) protected | 4 sites unprotected |
|---|---|---|---|---|
| Compromised | **4** | 92 | **12** | 380 |
| Web outage | 300 s | 10,800 s | — | — |
| C2 contacts | 4 | 9,532 | — | — |
| Legitimate sources blocked | 0 | 0 | 0 | 0 |
| Guard refusals | 3 (admin, remote worker) | — | — | — |

Per campaign, 1 enterprise site protected (time to block: median, seconds):

| Campaign | Reached | Blocked | At perimeter | Compromised | Block p50 / p95 |
|---|---|---|---|---|---|
| scan | 20 | 20 | 20 | 0 | 90 / 130 |
| brute force | 6 | 6 | 6 | 0 | 5 / 5 |
| slow brute force | 2 | 0 | 0 | 0 | never detected |
| spray | 14 | 14 | 14 | 0 | 15 / 25 |
| exploit | 10 | 10 | 10 | **4** | 5 / 5 |
| flood | 10 | 10 | 10 | 0 | 30 / 30 |
| lateral | 442 | 442 | 0 | 0 | 10 / 10 |
| C2 | 4 | 4 | 0 | 0 | 10 / 55 |

### Capacity: light owners on one node

Enterprise sites, protected; one Erlang node on the development host.

| Sites | Components | Wall time for 2 h | × real time | Step p95 | Step max | Memory | Per component |
|---|---|---|---|---|---|---|---|
| 1 | 462 | 4.3 s | 1,669 | 4.0 ms | 17 ms | 59 MB | 20 kB |
| 2 | 924 | 4.6 s | 1,551 | 4.4 ms | 29 ms | 66 MB | 16 kB |
| 4 | 1,848 | 5.1 s | 1,416 | 6.0 ms | 41 ms | 79 MB | 12 kB |
| 8 | 3,696 | 7.4 s | 970 | 9.0 ms | 65 ms | 109 MB | 15 kB |
| 16 | 7,392 | 14.2 s | 506 | 15 ms | 184 ms | 154 MB | 13 kB |
| 32 | 14,784 | 28.8 s | 250 | 29 ms | 295 ms | 253 MB | 13 kB |

A step covers 5 s; its worst case at 14,784 components is 0.3 s. Cost grows
about linearly: some 2 µs per component per step, 13 kB per component. By
that rate one node keeps up in real time with well over a million light
owners (eSE's own measurement: 1,000,000 on one node), so the light layer is
never the limit. Without protection the same run is 6 to 15 times slower:
every unblocked attack is traffic to count.

## What it shows

1. **The system view is most of the protection.** Scan, brute force, spray
   and flood sources were all stopped at the perimeter, because each was seen
   at 3 or more components. A component alone could not have stopped the
   flood: 200 sources at one server is far past its rate guard (30 an hour).
   In the small company (2 web servers) the flood's sources reach only 2
   components, under the system's rule, and the servers are out for its whole
   36 minutes: **a small site needs a lower perimeter threshold, or a flood rule
   per kind**.
2. **Exploits that succeed in seconds win against blocking after detection.**
   The 4 compromises are vulnerable web servers that 5 sources exploited inside
   the first 5-second step. Detection blocked every source within 5 s, too late
   for those. What protects there is patching or a filter in front (a WAF),
   not a faster block.
3. **Containment works.** Lateral movement from those 4 servers reached all 442
   internal components and was blocked at each within 10 s: no second
   compromise. Their C2 calls stopped at the first ones (a known indicator).
4. **The guards cost nothing here.** The locked-out administrator (a never-block
   network) and the signed-in remote worker were refused 3 times, and no
   legitimate source was blocked in any run.
5. **A gap: slow brute force.** 12 tries a minute stays under the 20-a-minute
   rule and is never detected. Antodon's R0 rules need a longer window
   (e.g. 100 failures in an hour) to see it.
6. **A finding about the production configuration, measured.** A production
   server never blocked its whole internal /16. The same enterprise
   run with that list (`never_block => [<<"10.20.0.0/16">>]`): **91 compromised
   instead of 4**. 87 are lateral: the compromised web servers attack from
   inside the never-block range, and every block of them is refused (141,153
   refusals). The never-block list should name the administrators' networks
   (and the VPN's clients where they sign in), not all internal ones.

## Limits

- Traffic is counted, not parsed: the rules see counts per source and kind of
  event, as Antodon's correlations do, not log lines.
- One node, one seed. Results across seeds and on the lab host are next.
- The attacker doesn't adapt (rotate addresses, slow down after a block).
- Light owners only: no model, no learning, no approvals by a person.

## Phase 2: full eagent owners

`apps/psim/src/psim_eagent.erl`. eagent's core (profiles, metrics, the
monitor, approvals; no web server, no model) runs in the simulation's node.
eSE attaches a **full eagent owner** to each chosen component, on top of its
light owner, and a group owner to each site; after every step the
component's readings (failed logins, exploits and probes per minute,
requests per second, suspect sources, blocks in the last hour, compromised,
C2 contacts, each with its normal range) go into eagent, and eagent's
monitor checks every owner once a minute and opens an alert (with an
analysis, here on the no-model path) when a reading leaves its range.

eagent's monitor runs on wall time, so these runs are **paced to real
time**: 10 minutes for 10 simulated minutes, with the scenario's attacks
compressed into them.

```bash
tools/sim.sh run profile=enterprise scale=1 duration_s=600 full_owners=critical   # or all, or N
```

### Results (2026-12-19, seed 1, 10 minutes paced, development host)

| Full owners | Components | Attach | Node memory | CPU (of one core) | Alerts | Components alerted | First alert after the attack, p50 / p95 | Compromised that raised their critical alert |
|---|---|---|---|---|---|---|---|---|
| 24 (critical, 1 site) | 462 | 48 ms | 102 MB | 0.2 % | 78 | 24 | 31 s / 61 s | 4 of 4 |
| 462 (all, 1 site) | 462 | 0.7 s | 106 MB | 1.5 % | 516 | 462 | 29 s / 57 s | 4 of 4 |
| 1,848 (all, 4 sites) | 1,848 | 11.4 s | 134 MB | 6.3 % | 1,523 | 1,404 | 29 s / 57 s | 12 of 12 |

The light layer's results are unchanged with full owners on top (the same
blocks, compromises and refusals as without them).

### What it shows

1. **Full owners are cheap at rest.** 1,848 eagent owners and their light
   owners fit in a 134 MB node using 6 % of one core. Memory and CPU are not
   what limits the number of full owners per node; at this rate a node of a
   few GB runs tens of thousands, as eSE reports (20,000).
2. **They add oversight, not speed.** Their first alert comes about 30 s
   (p95 a minute) after an attack reaches a component, bounded by the
   monitor's one-minute cycle, while the light owners block in 5 to 15 s.
   Every compromised component's owner raised its critical alert: the person
   is told, with an analysis, about exactly what the rules could not prevent.
3. **What limits them first is eagent itself, not resources:**
   - **attaching** grows faster than the owners: 0.7 s for 462, 11.4 s for
     1,848 (four times the owners, sixteen times the time). Each new owner
     that depends on its site's group makes eagent restart the related
     agents' prompts (`device_profiles`): worth a fix in eagent before tens of
     thousands;
   - **`metrics_max_series`** (10,000 by default) refuses new metric series
     past it: with 8 metrics an owner, about 1,250 owners per node. The
     simulation lifts it; a deployment would have to as well;
   - **the monitor's minute**: at 1,848 owners it runs 31 checks a second, well
     inside its limits (5,000 starts a second, 20,000 at once).
4. **Not yet measured:** a model. Every analysis here took the no-model path.
   With a local model the limit becomes the model's throughput: 1,523 alerts
   in 10 minutes is 2.5 analyses a second, far beyond a CPU model. Batching
   alerts per site (one analysis for a site's incident, as eSE's managers do)
   is the way to keep a model's load bounded.

### Next

- The same runs on the lab host (16 GB or more): 8 to 32 sites, all components
  with full owners, and several seeds.
- With a local model: analyses per minute it sustains, and per-site incident
  analysis instead of per-alert.
- The owner's approvals: actions the rules do not run automatically (isolating
  a compromised host) proposed by the full owner and decided by a person.
