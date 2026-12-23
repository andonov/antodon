#!/bin/bash
# SPDX-FileCopyrightText: 2026 The Antodon authors
# SPDX-License-Identifier: Apache-2.0
#
# Install the package in a clean Ubuntu container and check it (R0 W10.2):
# user, groups, token, permissions; the node starts as antodon on the
# bundled Erlang and makes its six agents; the antodon command works;
# remove keeps the data, purge removes everything. Without systemd in the
# container, the services' commands are run by hand as the units run them.
#   ci/deb-install-test.sh _build/pkg/antodon_*.deb [ubuntu:22.04 ubuntu:24.04]
set -euo pipefail
DEB="$(readlink -f "$1")"; shift
IMAGES=("${@:-ubuntu:22.04}")
for IMG in "${IMAGES[@]}"; do
  echo "=== $IMG"
  # no bind mount (a CI job may have only the Docker socket): the package goes in by docker cp
  CID=$(docker create "$IMG" bash -euo pipefail -c "$(cat <<'SCRIPT'

    fail() { echo "FAIL $*"; exit 1; }
    ok() { echo "ok   $*"; }
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null && apt-get install -y -qq curl >/dev/null
    # a person called antodon already has an account (as on the first real
    # install): the package must use its own _antodon and leave the person be
    useradd -m -u 1000 -s /bin/bash antodon 2>/dev/null || useradd -m -s /bin/bash antodon
    PERSON_BEFORE=$(id antodon)
    apt-get install -y -qq /tmp/antodon.deb > /tmp/install.log 2>&1 || { cat /tmp/install.log; fail install; }
    grep -q "sudo antodon setup" /tmp/install.log && ok "postinst says how to finish the setup"
    . /etc/os-release; ok "installed on $PRETTY_NAME ($(dpkg-query -W -f "\${Version}" antodon))"

    id _antodon | grep -q "(adm)" && id _antodon | grep -q "(systemd-journal)" || fail "antodon groups: $(id _antodon)"
    ok "user _antodon: $(id _antodon)"
    [ "$(id -u _antodon)" -lt 1000 ] || fail "_antodon is not a system user"
    [ "$(id antodon)" = "$PERSON_BEFORE" ] || fail "the person antodon was changed: $(id antodon)"
    ok "the person antodon left as it was"
    [ "$(stat -c "%U:%G %a" /etc/antodon/cli.token)" = "root:_antodon 640" ] || fail "token: $(stat -c "%U:%G %a" /etc/antodon/cli.token)"
    [ "$(wc -c < /etc/antodon/cli.token)" -eq 65 ] || fail "token length"
    [ "$(stat -c "%U:%G %a" /etc/antodon)" = "root:_antodon 750" ] || fail "/etc/antodon: $(stat -c "%U:%G %a" /etc/antodon)"
    [ "$(stat -c "%U:%G %a" /etc/antodon/antodon.conf)" = "root:_antodon 640" ] || fail "antodon.conf perms"
    [ "$(stat -c "%U:%G %a" /var/lib/antodon)" = "_antodon:_antodon 750" ] || fail "/var/lib/antodon perms"
    ok "token, settings and state directory with the right owners and modes"
    T1=$(cat /etc/antodon/cli.token)

    # the helper (antodon-helper.service), then the node (antodon.service) as antodon
    mkdir -p /run/antodon && chgrp _antodon /run/antodon && chmod 750 /run/antodon
    /usr/lib/antodon/bin/antodon-helper check-config >/dev/null || fail "helper config"
    /usr/lib/antodon/bin/antodon-helper serve > /tmp/helper.log 2>&1 &
    for i in $(seq 1 50); do [ -S /run/antodon/helper.sock ] && break; sleep 0.1; done
    [ -S /run/antodon/helper.sock ] || { cat /tmp/helper.log; fail "helper socket"; }
    ok "helper serving, allowed_user _antodon resolved"
    setpriv --reuid=_antodon --regid=_antodon --init-groups env -i PATH=/usr/bin:/bin HOME=/var/lib/antodon \
        /usr/lib/antodon/bin/antodon-start > /tmp/node.log 2>&1 &
    for i in $(seq 1 120); do curl -sf http://127.0.0.1:9440/health >/dev/null && break; sleep 0.5; done
    curl -sf http://127.0.0.1:9440/health >/dev/null || { tail -30 /tmp/node.log; fail "node did not start"; }
    ps -o user=,args= -C beam.smp | grep -q "^_antodon .*/usr/lib/antodon/erts-" || fail "node not _antodon on the bundled Erlang: $(ps -o user=,args= -C beam.smp)"
    ok "node up as _antodon on the bundled Erlang ($(ls -d /usr/lib/antodon/erts-*))"
    for i in $(seq 1 30); do
      # (|| true: under pipefail an early, empty answer would end the script before the retry)
      n=$(curl -sf -H "Authorization: Bearer $T1" http://127.0.0.1:9440/api/v1/instances | grep -o "\"id\":" | wc -l || true)
      [ "$n" -ge 6 ] && break; sleep 1; done
    [ "$n" -eq 6 ] || fail "agents: $n"
    ok "six component agents, the token from cli.token accepted"
    out=$(antodon status) || fail "antodon status: $out"
    echo "$out" | grep -q "blocked addresses 0" || fail "status: $out"
    echo "$out" | grep -q "helper" && fail "helper not reached: $out"
    ok "antodon status (as root, the token file)"
    su -s /bin/sh nobody -c "antodon status" >/tmp/nobody.out 2>&1 && fail "nobody may run antodon status"
    grep -q "run as root" /tmp/nobody.out || fail "nobody message: $(cat /tmp/nobody.out)"
    ok "a user without the token is told to use sudo"
    antodon verify-audit | grep -q "Audit log intact" || fail verify-audit
    ok "audit log intact"
    [ -z "$(grep -v "^{" /tmp/node.log | grep -v "^==>" | head -3)" ] || { grep -v "^{" /tmp/node.log | head -5; fail "node log not JSON"; }
    ok "node log is JSON"

    # remove keeps state and settings; purge removes everything
    pkill -f "antodon-helper serve" || true; pkill -u _antodon || true; sleep 1
    apt-get remove -y -qq antodon >/dev/null 2>&1
    [ -d /var/lib/antodon/stats ] && [ -f /etc/antodon/cli.token ] && id _antodon >/dev/null || fail "remove lost state"
    ok "remove keeps state, settings and the user"
    apt-get install -y -qq /tmp/antodon.deb >/dev/null 2>&1
    [ "$(cat /etc/antodon/cli.token)" = "$T1" ] || fail "reinstall replaced the token"
    ok "reinstall keeps the token"
    apt-get purge -y -qq antodon >/dev/null 2>&1
    [ ! -e /var/lib/antodon ] && [ ! -e /etc/antodon ] && ! id _antodon >/dev/null 2>&1 || fail "purge left something"
    ok "purge removes state, settings and the user"
    [ "$(id antodon)" = "$PERSON_BEFORE" ] && ok "purge kept the person antodon" || fail "purge touched the person antodon"
SCRIPT
)")
  docker cp "$DEB" "$CID:/tmp/antodon.deb"
  rc=0; docker start -a "$CID" || rc=$?
  docker rm -f "$CID" >/dev/null
  [ "$rc" -eq 0 ] || exit "$rc"
done
