<!--
SPDX-FileCopyrightText: 2026 The Antodon authors
SPDX-License-Identifier: Apache-2.0
-->
# Blocking attackers

Antodon blocks the IPv4 and IPv6 addresses that attack the host. It reads
what each service writes, detects the attack, opens a finding, and blocks the
source in its own nftables table for a set time. With the owner's choice it
does this automatically; otherwise each block waits for the owner's approval.

## What is detected, and blocked

| Attack | Seen in | Rule | Blocked for |
|---|---|---|---|
| SSH brute force: 20 failures from one address in 5 minutes | the journal (sshd) | `antodon-r0-ssh-brute-force` | 24 h |
| Slow SSH brute force: 10 failures in an hour | the journal | `antodon-perimeter-ssh-slow-brute-force` | 24 h |
| SSH password spray: 10 user names in 10 minutes | the journal | `antodon-r0-ssh-password-spray` | 24 h |
| A successful SSH logon after a brute force | the journal | `antodon-r0-ssh-success-after-brute-force` | 7 days |
| Web vulnerability scan: 3 refused requests for known attack paths (`/.env`, `/.git/`, `wp-login.php`, admin panels, exploits) in 10 minutes | nginx's access log | `antodon-perimeter-web-scan` | 24 h |
| A burst of 404s: 40 in 5 minutes | nginx's access log | `antodon-perimeter-web-404-burst` | 6 h |
| OpenVPN probed: 3 packets without the server's key, or failed handshakes, in 10 minutes | the journal (openvpn) | `antodon-perimeter-vpn-scan` | 24 h |
| Port scan: 8 different closed ports in 5 minutes | the firewall's drop log (below) | `antodon-perimeter-port-scan` | 24 h |
| Mail login brute force: 10 failures in 10 minutes | the journal (Postfix SASL, Dovecot) | `antodon-perimeter-mail-brute-force` | 24 h |
| Mail password spray: 5 accounts in 10 minutes | the journal (Postfix, Dovecot) | `antodon-perimeter-mail-spray` | 24 h |
| Web login brute force: 10 refused logins (POST answered 401/403) in 10 minutes | nginx's access log | `antodon-perimeter-web-login-brute-force` | 6 h |
| Slow web login brute force or spray: 20 refused logins in an hour | nginx's access log | `antodon-perimeter-web-login-slow` | 6 h |
| HTTP flood: 600 requests in a minute (never for a proxy's address) | nginx's access log | `antodon-perimeter-web-flood` | 1 h |

Every block expires by itself: the kernel removes the address when its time
is up, even if Antodon is stopped. A repeat offender is blocked again at its
next attack.

## Coordinated attacks

Many attackers stay under every per-address threshold: on a production server, 311 of
436 SSH attackers in two days never made 10 failures in an hour. Together
they are one attack. Over the last hour, every 30 seconds, Antodon looks for
four patterns (`detect_campaign`):

| Pattern | Fires when | Members blocked (24 h) |
|---|---|---|
| Shared dictionary | 5 or more addresses tried the same set of 2 or more SSH user names, or the same set of web attack paths | each with 2 or more attempts |
| One network | 4 or more attacking addresses in one /24 (IPv4) or /48 (IPv6) | each with 2 or more attempts; with 8 or more attackers, the whole range at once |
| Several services | one address tried 2 or more kinds of attack (SSH, web probes, OpenVPN probes, closed ports), 3 attempts in all | the address |
| Distributed surge | distinct attackers of one kind in 10 minutes at least 3 times the usual (the median of the 2 hours before) and at least 20 | each with 3 or more attempts in the hour, while it lasts |

Each campaign is one finding with its members, updated as it grows. A
member must have been active in the last 30 minutes, and each is asked for
once. At most 20 block requests go out per evaluation, and only within the
guard's headroom: 30 of its 120 hourly automatic actions are kept for the
direct rules. Blocking a campaign never pauses automation; members that
must wait are asked for later. On a production server, scanner farms of whole /24s
were the largest campaigns in the first hour.
A surge needs 2 hours of history: after a restart, the usual rate is not
known yet.

Replayed over two days of a production server's SSH attacks, this found 3
shared-list campaigns and 2 surges. It would have blocked 67 addresses, at
most 14 in an hour.

### Range blocks

A network with 8 or more attackers in the hour (scanner farms take whole
/24s) is blocked as one range: one block instead of one per address, and
the farm's next address is already covered. A range is at most a /24 (IPv4)
or a /48 (IPv6), inbound only, for 24 hours. Never blocked as a range:
- a range that overlaps a proxy's (`proxies.list`: Cloudflare);
- loopback, private, link-local, shared or reserved space;
- a range holding one of the host's own addresses;
- a range overlapping the never-block list;
- a range holding an address with a live SSH, login or VPN session.

The owner can block or lift a range too: `sudo antodon block 203.0.113.0/24`,
`sudo antodon unblock 203.0.113.0/24`.

## Trying a new rule first: shadow

A rule can run in shadow: it matches as usual but raises no finding and
asks for no block; it only records what it would have done. A rule ships in
shadow with `"x-antodon-stage": "shadow"`; the owner can put any rule in
shadow, and back:

```sh
curl -H "Authorization: Bearer $T" -d '{"rule":"antodon-perimeter-web-login-slow","stage":"shadow"}' \
     http://127.0.0.1:9440/api/v1/rules/stage        # shadow | active | default (the rule's own)
curl -H "Authorization: Bearer $T" http://127.0.0.1:9440/api/v1/rules
```

`/api/v1/rules` shows each rule's stage and, for its time in shadow, the
hits, the addresses (the 50 most recent), and how many of them the active
rules blocked anyway. A rule whose addresses the others block finds
attackers; one whose addresses nobody else blocks finds them earlier, or is
wrong: read the list before making it active. The stage survives restarts
and every change is in the audit log (`rule.stage`). On several hosts, the
fleet controller rolls a rule out: shadow everywhere, then a canary, then
everywhere (`docs/fleet.md`).

## What is never blocked

- **The never-block list** (`/etc/antodon/never-block.list`): the networks you
  administer from. The helper refuses them, whatever asks.
- **Live sessions:** the address of a live SSH or login session to this host.
- **The host's own addresses** and loopback.
- **Proxies** (`/etc/antodon/proxies.list`): a request through Cloudflare or
  another proxy comes from the proxy's address, not the visitor's. Blocking
  it would cut off everyone the proxy carries, and would not stop the
  attacker anyway. The finding is kept; no block is asked for. The list
  ships with Cloudflare's ranges. Remove them if the host is not behind
  Cloudflare, and add your own proxies or load balancers. An edit takes
  effect at once.

## Turning on automatic blocking

Blocking is automatic for a component when its response policy lists
`block_ip`, and the kill switch is off:

```
T=$(sudo cat /etc/antodon/cli.token)
for c in ssh firewall; do
  curl -s -X PUT -H "Authorization: Bearer $T" -H 'content-type: application/json' \
       -d '{"response_policy": {"automatic": ["block_ip"]}}' http://127.0.0.1:9440/api/profiles/$c
done
sudo antodon kill-switch off
```

SSH attacks belong to the `ssh` component. Web, OpenVPN and port scans belong
to `firewall`, the component whose job is the host's perimeter.

- **The guard:** at most 120 automatic actions an hour (respond app env
  `max_automatic_per_hour`). Past that, automation pauses until the owner
  resumes it (`sudo antodon resume`). Short blocks (an hour or less: a
  flood's) have their own budget, 600 an hour (`max_volume_per_hour`). Past
  it they wait, and nothing pauses. A flood from hundreds of addresses cannot
  use up what brute force and scans need.
- **An office or a partner behind one address** (NAT) can look like a slow
  login spray (20 failed web logins in an hour). List such addresses in the
  never-block list.
- **Stopping everything at once:** `sudo antodon kill-switch on` (add
  `--rollback` to also lift every active block).
- **Holding one component:** `sudo antodon hold ssh --reason "incident 42"`
  (or `all`: the whole host). Its automatic actions wait for your approval;
  yours run; the others go on. `sudo antodon release ssh`. Kept across
  restarts, in the audit log (`hold.on`, `hold.off`), shown by `antodon
  status`. On several hosts the fleet controller holds an asset or a tier
  (`docs/fleet.md`).
- **Lifting one block:** `sudo antodon unblock <ip>`.
- **What is blocked now:** `sudo antodon status`, the console's Firewall page,
  and `GET /api/v1/firewall`.

## The firewall's drop log (port scans)

Port scans are seen in what the host firewall drops. Add a LOG rule as the
last rule of INPUT, before the drop policy. It is limited per source, so a
flood does not fill the journal:

```
sudo iptables  -A INPUT -m conntrack --ctstate NEW -m hashlimit --hashlimit-upto 20/min --hashlimit-burst 40 \
     --hashlimit-mode srcip --hashlimit-name antodon-drop  -j LOG --log-prefix "antodon-drop: " --log-level info
sudo ip6tables -A INPUT -m conntrack --ctstate NEW -m hashlimit --hashlimit-upto 20/min --hashlimit-burst 40 \
     --hashlimit-mode srcip --hashlimit-name antodon-drop6 -j LOG --log-prefix "antodon-drop: " --log-level info
sudo netfilter-persistent save      # or your firewall's own way of keeping rules
```

With ufw, use `ufw logging low` instead and adapt the prefix. Without a drop
log, port scans are not detected; everything else still is.

## Web logs

nginx's access log (`/var/log/nginx/access.log`, the default combined format)
is read from the end; old requests are history, not attacks to answer now.
Other files: collect app env `nginx_logs`. A host without nginx simply has no
web findings.
