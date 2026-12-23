<!--
SPDX-FileCopyrightText: 2026 The Antodon authors
SPDX-License-Identifier: Apache-2.0
-->
# The configuration baseline (posture)

Antodon keeps the host's configuration as facts, and tells the owner when
one differs from what they accepted: a port newly open to the internet, a
new member of sudo, root's SSH login allowed, automatic updates turned off.
`integrity` says *a file changed*; posture says *what it means*.

## The facts

| Fact | From |
|---|---|
| `port:v4:tcp/22` = exposed, filtered, ... | the firewall audit (netaudit): what listens, and what the firewall makes of it from the internet |
| `container:<name>` = image, privileged, network, ports | the firewall audit (Docker) |
| `sysctl:<name>` | the kernel's network settings the audit reads |
| `ssh:<option>` | sshd's effective setting: the global part of `sshd_config`, `Include` read in place, the first value wins, sshd's default when unset |
| `account:uid0:<name>`, `account:login:<name>` | `/etc/passwd`: uid 0, a login shell |
| `group:<sudo, admin, wheel, docker>:<name>` | `/etc/group` (docker's members have root's power) |
| `updates:unattended` = 1, 0, unset | APT's `Unattended-Upgrade` |

The files are read by the helper, as root, as for the integrity checks
(cloud images keep `sshd_config.d` files readable by root only).

| `suid:<path>` | a setuid or setgid program (a scan every 6 hours of /usr, /etc, /opt, /boot) |
| `docker:socket` | the Docker socket's mode and group |

## Permissions: what is wrong now

Besides the drift, the permissions of what an attacker uses are checked
against a policy, whatever they were before. Each violation is a finding
`permissions:<path>` until it is fixed:

| Severity | Examples |
|---|---|
| 5 | `/etc/shadow` or `gshadow` readable by others; `passwd`, `group`, sudoers, sshd's settings, cron, service units, the loader's settings, PAM, login scripts or the firewall's saved rules writable by group or others (or not root's); an `authorized_keys` writable by others; a system directory (`/`, `/etc/...`, `/usr/bin`, `/usr/local/bin`, `/boot`, ...) writable by others; a Docker, containerd, podman, CRI-O or libvirt socket anyone may write; a world-writable file in a directory of programs |
| 4 | an SSH host private key readable by others; an `authorized_keys` or crontab owned by another user; Antodon's operator token readable by others; a world-writable file elsewhere in /etc, /usr, /opt, /boot (one finding per directory) |
| 3 | root's home open to others |

What the node cannot see itself (sudoers.d, users' `authorized_keys`,
crontabs) the helper reads as root; directories and sockets the node stats.
`/tmp` and `/var/tmp` are not checked: the node's are private to it.
A new setuid program is drift (severity 4); the first scan's join the
baseline as they are, as does any new kind of fact.

## The baseline and the drift

Every 15 minutes (`posture` app env `every_minutes`) the facts are compared
with the baseline. The first check makes it. Each fact that differs is a
finding, `posture:<fact>`, on its component, until it is back or accepted:

| Severity | Examples |
|---|---|
| 5 | a new account with uid 0; `PermitRootLogin yes`; `PermitEmptyPasswords yes` |
| 4 | a port newly open to the internet; password logins on; a new sudo or docker member; a privileged container |
| 3 | a new container; a new account that can log in; automatic updates off |
| 2 | another change (a kernel setting, a container's image) |
| 1 | stricter than before (a port closed, password logins off) |

From severity 3 it reaches the owner's phone (docs/notifications.md).

```sh
sudo antodon posture [--run]                  # the facts, the drift
sudo antodon posture accept group:sudo:anto   # it was meant: the baseline takes it
sudo antodon posture accept --all
```

`GET /api/v1/posture`, `POST /api/v1/posture/run`, `POST /api/v1/posture/accept`
(`{"facts": [...]}` or `{"facts": "all"}`); accepting is in the audit log
(`posture.accept`). The baseline is `/var/lib/antodon/posture/baseline.term`.

## Several hosts: the weakest member

With the fleet controller and a graph that gives assets tiers
(`docs/fleet.md`), each tier's members are compared on what should be alike:
SSH's settings, automatic updates, the kernel's network settings. A member
weaker than its tier's majority (more than half hold the usual value; a
tier of 3 or more) is a finding on the controller, `fleet:posture:<host>:<fact>`,
cleared once it is not: an attacker starts with the weakest host.
