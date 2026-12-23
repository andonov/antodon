# Antodon

**An [eAgent](https://github.com/quanterall/eagent)-based security agent for
Ubuntu servers** (22.04 and later): it watches the server's logs
and configuration, detects attacks, blocks attackers in its own firewall
table, and tells its owner what needs them, on the console, by mail or in a
chat on their phone. One agent per part of the server (SSH, accounts, the
firewall, the network, packages, the OS) answers questions about it and
explains its findings; without a model it answers from prepared
explanations, with a local model it reasons.

It is one Erlang/OTP 27 node, a small privileged helper in Rust, and
optionally a Messenger companion in Go, built on
[eAgent](https://github.com/quanterall/eagent) and
[eSE](https://github.com/quanterall/eagent-swarm-engine) (`docs/BASE.md`).

## What it does

| | |
|---|---|
| **Detection** | Sigma rules over OCSF events from journald, nginx, the kernel's firewall log, Postfix and Dovecot: SSH, mail and web login brute force and sprays, web scans, port scans, VPN probes, HTTP floods; coordinated attacks (one password list, one network, a surge); indicators of compromise ([blocking-attackers](docs/blocking-attackers.md)) |
| **Recurring attackers** | an attacker recognised by what it does (its user names, paths, ports, rhythm, tools), not its address: the same actor back weeks later from new addresses, its new addresses blocked at once; and what points to its source (its download servers, its scanners) ([actors](docs/actors.md)) |
| **Response** | blocks an address or a whole /24 in its own nftables table, with lock-out protection (never the owner's own session or never-block list), a rate guard, a kill switch, holds per component, and approvals for what the policy does not make automatic |
| **Integrity** | the files an attacker changes to stay, and system programs against their packages' checksums ([integrity](docs/integrity.md)) |
| **Configuration** | a baseline of ports, containers, SSH settings, privileged accounts, setuid programs and updates, and its drift; the permissions of what matters against a policy ([posture](docs/posture.md)) |
| **Firewall audit** | the host's iptables, routes and Docker networks: what is reachable from the internet, and through which rule |
| **Port knocking** | signed single-packet knocks that open SSH to one address for a while ([port-knocking](docs/port-knocking.md)) |
| **Several hosts** | a fleet controller: attackers seen across hosts, a system's dependency graph (lateral movement, blast radius), rules rolled out shadow → canary → active, owner agents for critical assets ([fleet](docs/fleet.md)) |
| **Notifications** | what needs the owner, not each attacker blocked: the Averato Messenger, mail ([notifications](docs/notifications.md)) |
| **A digital twin** | a simulation of a whole site under attack, running Antodon's real detection ([protection-sim](docs/sim/protection-sim.md)) |

## Install

Antodon is a Debian package for Ubuntu 22.04 and later (amd64, arm64).
From a release, or built from this tree with Docker:

```sh
packaging/build.sh                    # _build/pkg/antodon_<version>_<arch>.deb
sudo apt install ./_build/pkg/antodon_*.deb
sudo antodon setup                    # the owner's sign-in, automatic SSH blocking, never-block addresses
```

Nothing is blocked automatically until `antodon setup` (or the owner) turns
it on for a component. The console and the API listen on `127.0.0.1:9440`
only: open them through an SSH tunnel.

```sh
sudo antodon status | findings | block <ip> | unblock <ip> | posture | firewall-audit | ...
```

## What runs, and with which rights

- **`antodon.service`**, the node: user `_antodon`, no capabilities, a
  systemd sandbox (read-only system, private `/tmp`, no home directories),
  AppArmor. It reads logs; it changes nothing on the system itself.
- **`antodon-helper.service`**: root with `CAP_NET_ADMIN` and
  `CAP_DAC_READ_SEARCH` only, an enforcing AppArmor profile, a fixed set of
  actions on a Unix socket only the node may use: the firewall table, and
  reading the files the checks need. Every action is in the audit log.
- **`antodon-peer.service`**, only once a phone is paired: the Messenger's
  companion, a user made at start, no files of the node, outbound only.

[SECURITY.md](SECURITY.md) has the threat model and how to report a problem.

## Develop

```sh
make ci          # warnings as errors, xref, every test, the smoke test, licences
./run.sh         # a development node in the foreground (port 9440, data in ./data)
(cd helper && cargo test)
(cd tools/peer && go test ./...)
```

[CONTRIBUTING.md](CONTRIBUTING.md) says how to send a change.

## Licence

Apache-2.0 ([LICENSE](LICENSE), [NOTICE](NOTICE)). eAgent and eSE are
Quanterall's, Apache-2.0; third-party code keeps its own licence
([REUSE.toml](REUSE.toml), `LICENSES/`).
