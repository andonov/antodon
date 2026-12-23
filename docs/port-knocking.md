<!--
SPDX-FileCopyrightText: 2026 The Antodon authors
SPDX-License-Identifier: Apache-2.0
-->
# Port knocking between Antodon hosts

One Antodon host opens SSH on another for itself: it sends one signed UDP
packet, and the other host lets its address reach SSH for a few minutes.
With the SSH gate on, SSH is closed to everyone else, except the addresses
you always connect from (the never-block list).

## How it works

```
 host A (knocks)                                  host B (opens SSH)
 antodon knock lab-b                              ufw drops the packet: the port stays closed,
   └ node A signs a knock ── UDP 62201 ──────────►  but nftables copies it first (NFLOG) to
     (Ed25519, for B only,                          antodon-helper ─► node B checks it:
      time, nonce, minutes)                           A's key? for B? within 30 s? never seen?
                                                    └ helper: A's address may reach SSH, 2 min
 ssh lab-b  ──────────────────────── TCP 22 ─────►  (live sessions stay when it expires)
```

- **Single packet, signed.** This is not a sequence of ports that anyone
  on the path can watch and repeat: each knock is signed with the sender's
  Ed25519 key, names the host it is for, carries the time and a random
  nonce, and opens SSH only once.
- **The address SSH opens for is the packet's source address,** never a
  field in it. A knock captured on the way cannot open SSH for anyone else.
  Behind NAT, that is the NAT's public address.
- **The knock port stays closed.** Nothing listens on it, and your firewall
  keeps dropping packets to it. The kernel copies each one to the helper
  before it is dropped. Do not allow the port in ufw.
- **Nothing is opened in your firewall.** Antodon's own table can only
  restrict. The SSH gate drops new SSH connections that are not let in. If
  ufw itself denies SSH, a knock cannot open it. With the gate on, allow SSH
  in ufw and let the gate do the restricting.
- **A block wins.** A blocked address stays blocked even if it knocks
  correctly.
- Every opening and every refused knock goes to the audit log
  (`knock.ssh_opened`, `knock.refused`; `knock.sent` on the knocking side).

## Setting it up (two hosts, lab-a and lab-b)

1. **On each host:** turn on receiving in `/etc/antodon/helper.toml` and
   restart the helper:

   ```toml
   knock_port = 62201
   # optional: new SSH connections only from never_block and from knocks
   # ssh_gate = true
   ```

   `sudo systemctl restart antodon-helper`. With `ssh_gate`, first make
   sure the never-block list holds the networks you administer from. The
   helper refuses to start with a gate and an empty never-block list.
2. **Exchange keys.** On each host, `sudo antodon knock key` prints its line,
   for example `lab-a 3q2+7w...=`.
3. **On lab-b, list lab-a** (it may knock here):

   `sudo antodon knock add lab-a 3q2+7w...= from=203.0.113.0/24`

   `from=` is optional: it limits the addresses lab-a's knocks may come from.
4. **On lab-a, list lab-b** with its host (to knock on it):

   `sudo antodon knock add lab-b Zm9v...= lab-b.example.org:62201`
5. **Knock:** on lab-a, `sudo antodon knock lab-b` sends the knock, then
   checks that SSH on lab-b answers. Then `ssh lab-b` within two minutes.

`sudo antodon knock` shows this host's line, whether it receives knocks, its
peers, and the recent knocks with why any were refused.

## The peers file

`/etc/antodon/knock-peers`, one peer a line:

```
name  public-key  [host[:port]]  [from=CIDR,...]  [ttl=SECONDS]
```

| Field | Meaning |
|---|---|
| name | letters, digits, `-`, `_`, `.` |
| public-key | the peer's line from `antodon knock key` |
| host[:port] | where to knock to open SSH there; leave it out for a peer that only knocks here. IPv6: `[2001:db8::5]:62201` |
| from= | the only addresses its knocks are accepted from |
| ttl= | the longest its knock opens SSH here (10 to 3600 s, default 300). The helper's `knock_max_ttl_s` caps it again |

The file is read at each knock: a change takes effect at once.

## Limits and failure modes

- **Clocks:** knocks older or newer than 30 s are refused. Keep NTP on.
- **Rates:** the helper takes at most 20 knocks a minute from one address
  and 50 a second overall, and opens SSH at most 30 times a minute.
- **The key** is at `/var/lib/antodon/knock/ed25519.key`, mode 0600, made
  at the node's first start. If it is lost or leaks, delete it, restart the
  node and give the new line to every peer.
- **If the node is down,** knocks are not checked and nothing opens. With
  the gate on, SSH is then reachable from the never-block list only. That
  is what the never-block list is for.
