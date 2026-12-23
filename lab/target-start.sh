#!/bin/bash
# SPDX-FileCopyrightText: 2026 The Antodon authors
# SPDX-License-Identifier: Apache-2.0
#
# Inside the lab's target container: what systemd would start on a real
# server, by hand (no systemd in a container): journald, sshd, Antodon's
# helper (real nftables, in the container's own network namespace) and
# node. The package is installed already.
set -euo pipefail
mkdir -p /run/systemd/journal /var/log/journal /run/sshd
/lib/systemd/systemd-journald >/dev/null 2>&1 &
for i in $(seq 1 50); do [ -S /run/systemd/journal/dev-log ] && break; sleep 0.1; done
ln -sf /run/systemd/journal/dev-log /dev/log
# what systemd-journal-flush.service and systemd-tmpfiles do at boot: the
# persistent journal in /var/log/journal, readable by group systemd-journal
journalctl --flush >/dev/null 2>&1 || true
systemd-tmpfiles --create --prefix /var/log/journal --prefix /run/log/journal >/dev/null 2>&1 || true
/usr/sbin/sshd
install -d -o root -g _antodon -m 0750 /run/antodon
/usr/lib/antodon/bin/antodon-helper restore >/tmp/helper-restore.log 2>&1 || true
/usr/lib/antodon/bin/antodon-helper serve >/tmp/helper.log 2>&1 &
for i in $(seq 1 50); do [ -S /run/antodon/helper.sock ] && break; sleep 0.1; done
setpriv --reuid=_antodon --regid=_antodon --init-groups env -i PATH=/usr/bin:/bin HOME=/var/lib/antodon \
    /usr/lib/antodon/bin/antodon-start >/tmp/node.log 2>&1 &
for i in $(seq 1 120); do curl -sf http://127.0.0.1:9440/health >/dev/null && break; sleep 0.5; done
curl -sf http://127.0.0.1:9440/health >/dev/null || { tail -20 /tmp/node.log; exit 1; }
echo "target up"
