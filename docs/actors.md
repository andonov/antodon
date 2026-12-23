<!--
SPDX-FileCopyrightText: 2026 The Antodon authors
SPDX-License-Identifier: Apache-2.0
-->
# Recurring attackers: actors

Attackers change addresses: a botnet comes back next week from addresses
never seen before, so blocking addresses alone always starts again from
zero. Antodon also recognises an attacker by **what it does**, and keeps it
as an **actor**.

## What an actor is made of

Per attacking address, a fingerprint (`detect_actor_fp`):

| | |
|---|---|
| what it tries | the user names (SSH, mail), the web paths, the closed ports in the order it probes them |
| its tools | its web User-Agents |
| its rhythm | the time between its attempts, the hours of the day it works |
| its network | its /24 |
| its servers | the hosts its requests tell a victim to download from (`wget http://...` in a path, a URL in a User-Agent) |

Every minute, an address with 5 attempts or more joins the actor its
fingerprint matches, or, an attacker by its own evidence (a probe, a web
attack path, a keyless VPN packet, or 10 failed logins), starts a new one.
**Two independent features must agree:** one public password list or one
scanner's path list is used by unrelated botnets, so it never groups them
alone (a shared download server counts double: it is not public). Actors
are kept 90 days, with every address they used.

## Waves

Activity 6 hours or more after an actor's last attempt is a new **wave**.
When an actor comes back (a second wave or more):

- a finding `actor:<id>:wave:<n>`: "Attacker A-3 is back: wave 3, 46
  addresses so far";
- its new addresses are asked to be blocked at once (24 hours, through
  respond: the component's policy, the guard and the never-block list
  decide), before each reaches a threshold of its own.

Stored events replayed when the node starts teach the actors but never
raise a finding or ask for a block, and waves are cut by the attempts' own
times: a restart is not a wave.

## Where it comes from

One server cannot see past the address that connects to it: attackers use
botnets, hijacked machines, VPNs and proxies. So Antodon does not claim an
origin; it shows what points to one, each with its confidence:

| Confidence | What | Why |
|---|---|---|
| high | **download servers** | hosts its requests tell a victim to fetch code from: the attacker's own infrastructure, not a relay. Seen for the first time: a finding `actor:<id>:payload` (block it outbound, report it to its network's abuse contact) |
| medium | **scanners** | addresses that probed the ports a wave then attacked, in the 2 hours before it: often the operator's |
| low | **first address** | the actor's earliest: sometimes a test from the operator's own machine |
| low | **networks** | the /24s many of its addresses come from |

```sh
sudo antodon actors          # every actor: waves, addresses, what it does
sudo antodon actor A-3       # its waves, its addresses, where it points to
```

`GET /api/v1/actors`, `GET /api/v1/actors/<id>`.
