<!--
SPDX-FileCopyrightText: 2026 The Antodon authors
SPDX-License-Identifier: Apache-2.0
-->
# File integrity checks

Every 15 minutes Antodon compares the files an attacker changes to stay on a
host with how they were at the last check. Once a day it compares the system
programs an attacker replaces with what their packages installed. Each
change is a finding on its component, with what changed.

## What is watched

| What | Files | Component |
|---|---|---|
| Accounts | `/etc/passwd`, `group`, `shadow`, `gshadow` | accounts |
| sudo | `/etc/sudoers`, `/etc/sudoers.d/*` | accounts |
| SSH | `sshd_config` and its drop-ins, host public keys | ssh |
| SSH keys | root's and every user's `~/.ssh/authorized_keys` | ssh |
| Scheduled jobs | `/etc/crontab`, `/etc/cron.*`, users' crontabs | os-linux |
| Services | `/etc/systemd/system` (units, drop-ins, enabled links) | os-linux |
| Login and startup | `/etc/profile`, `profile.d`, `bash.bashrc`, `environment`, root's `.bashrc` and `.profile`, `rc.local`, `update-motd.d` | os-linux |
| The loader | `/etc/ld.so.preload`, `ld.so.conf` | os-linux |
| PAM | `/etc/pam.d/*`, `security/access.conf`, `limits.conf` | os-linux |
| Name resolution | `nsswitch.conf`, `hosts`, `hosts.allow`, `hosts.deny` | network |
| Firewall rules | `/etc/iptables/rules.v4`, `rules.v6`, `nftables.conf`, ufw's rules | firewall |
| Antodon | `/etc/antodon/*` | os-linux |
| System programs | `sshd`, `sudo`, `su`, `login`, `passwd`, `bash`, `ls`, `ps`, `ss`, `systemctl`, `crontab`, `curl`, ... and the PAM modules, against their packages' checksums (daily) | os-linux |

## What a finding says

- **Files without secrets:** the lines added and removed. A new user in
  `/etc/passwd`, a key added to `authorized_keys`, a new cron line.
- **`/etc/shadow` and `/etc/gshadow`:** whose entry was added, removed or
  changed (a password, its expiry or a lock). Never a password hash: the
  helper sends a hash of each user's line, not the line.
- **Other secret files** (Antodon's token and settings): that the content
  changed, not what.
- **Mode, owner, group, symlink target**, when they change.

## Package updates

When dpkg installed, upgraded or removed packages since the last check (its
log), the changes it explains are informational: a package's own scripts
change files in `/etc`. No package writes users' SSH keys, users' crontabs
or `/etc/ld.so.preload`, so changes to those keep their severity.

## How it works

The helper reads the files (it runs as root, with `CAP_DAC_READ_SEARCH`:
read and search only, never write). It sends their hashes, metadata, and the
content of files without secrets. The node keeps the baseline
(`/var/lib/antodon/integrity/baseline.term`), compares, and moves the
baseline on after each check, so each change is reported once. The first
check after installation only records the baseline.

- `sudo antodon integrity [--run]`: the last check, or a check now.
- `GET /api/v1/integrity`, `POST /api/v1/integrity/run`.
- Settings (integrity app env): `every_minutes` (15; 0: only when asked),
  `binaries_every_hours` (24).
