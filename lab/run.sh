#!/bin/bash
# SPDX-FileCopyrightText: 2026 The Antodon authors
# SPDX-License-Identifier: Apache-2.0
#
# Antodon's integration lab in containers (R0 W10.4, plan §6.3): a target
# with the .deb, journald, sshd, the helper on real nftables in the
# container's own network namespace (nothing of the host's firewall is
# touched), and an attacker, on an internal Docker network (no route out).
# Each scenario gets a fresh target. No model is configured anywhere.
#   lab/run.sh _build/pkg/antodon_*.deb [22.04 24.04] [scenario ...]
# Scenarios: s1-auto s1-approve kill-switch lockout expiry signals ioc restart (default: all)
set -euo pipefail
LAB="$(cd "$(dirname "$0")" && pwd)"
DEB="$(readlink -f "$1")"; shift
RELEASES=(); SCEN=()
for a in "$@"; do case "$a" in 2*.04) RELEASES+=("$a");; *) SCEN+=("$a");; esac; done
[ ${#RELEASES[@]} -gt 0 ] || RELEASES=(22.04 24.04)
[ ${#SCEN[@]} -gt 0 ] || SCEN=(s1-auto s1-approve kill-switch lockout expiry signals ioc restart)
RUN=$(date +%s)$$; NET=antodon-lab-$RUN; FAILED=0
cleanup() { docker ps -aq --filter "name=antodon-lab-.*-$RUN" | xargs -r docker rm -f >/dev/null; docker network rm "$NET" >/dev/null 2>&1 || true; }
trap cleanup EXIT

# images: built from a context holding only what they need
CTX=$(mktemp -d); trap 'cleanup; rm -rf "$CTX"' EXIT
cp "$DEB" "$CTX/antodon.deb"; cp "$LAB/target-start.sh" "$LAB/Dockerfile.target" "$LAB/Dockerfile.attacker" "$CTX/"
for R in "${RELEASES[@]}"; do
  docker build -q --build-arg RELEASE="$R" -t "antodon-lab-target:$R" -f "$CTX/Dockerfile.target" "$CTX" >/dev/null
done
docker build -q -t antodon-lab-attacker -f "$CTX/Dockerfile.attacker" "$CTX" >/dev/null
docker network create --internal "$NET" >/dev/null

ok() { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; FAILED=1; return 1; }
T() { docker exec "$TGT" "$@"; }
api() { T sh -c "curl -sf -H \"Authorization: Bearer \$(cat /etc/antodon/cli.token)\" $*"; }
in_set() { T nft -j list set inet antodon in4 2>/dev/null | grep -q "\"$1\""; }
# one attacker container per scenario: its address is the one the findings name
new_attacker() {
  ATT="antodon-lab-att-$1-$RUN"
  docker run -d --name "$ATT" --network "$NET" antodon-lab-attacker sleep 900 >/dev/null
  IP=$(docker exec "$ATT" hostname -I | awk '{print $1}')
}
attack() {   # N wrong passwords for victim, one connection each; prints how many reached sshd
  docker exec "$ATT" bash -c "
    reached=0
    for i in \$(seq 1 $1); do
      out=\$(sshpass -p wrong-\$i ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 \
              -o PreferredAuthentications=password -o PubkeyAuthentication=no -o NumberOfPasswordPrompts=1 \
              victim@target true 2>&1) || true
      echo \"\$out\" | grep -qi 'permission denied' && reached=\$((reached+1))
    done
    echo \$reached"
}
finding_for() { api "http://127.0.0.1:9440/api/v1/findings" | python3 -c "
import json,sys; ip=sys.argv[1]
print(sum(1 for f in json.load(sys.stdin)['findings'] if ip in (f.get('entity') or '') and f['title']=='SSH brute force'))" "$1"; }
auto_block() {  # the ssh component's policy, as antodon setup sets it
  api "http://127.0.0.1:9440/api/v1/instances/ssh" | python3 -c "
import json,sys; p=json.load(sys.stdin)['profile']; p['response_policy']={'automatic': ['block_ip'] if sys.argv[1]=='yes' else []}
print(json.dumps(p))" "$1" > "$CTX/p.json"
  docker cp "$CTX/p.json" "$TGT:/tmp/p.json"
  T sh -c 'curl -sf -X PUT -H "Authorization: Bearer $(cat /etc/antodon/cli.token)" -H "content-type: application/json" \
           --data @/tmp/p.json http://127.0.0.1:9440/api/v1/instances/ssh >/dev/null'
}
wait_for() { for i in $(seq 1 "$1"); do eval "$2" && return 0; sleep 1; done; return 1; }

new_target() {   # NAME [DIR: copied to /etc/antodon/... before the target starts]
  TGT="antodon-lab-target-$1-$RUN"
  # --init: an init that reaps exited processes, as systemd does (with sleep as
  # PID 1 a killed node stayed a zombie and looked alive)
  docker create --init --name "$TGT" --hostname target --network "$NET" --network-alias target --cap-add NET_ADMIN \
      "antodon-lab-target:$R" >/dev/null
  [ -n "${2:-}" ] && docker cp "$2" "$TGT:/etc/antodon/"
  docker start "$TGT" >/dev/null
  wait_for 90 'T curl -sf http://127.0.0.1:9440/health >/dev/null 2>&1 && [ "$(api http://127.0.0.1:9440/api/v1/instances | grep -o "\"id\":" | wc -l)" -ge 6 ]' \
    || { T tail -20 /tmp/node.log; bad "target did not come up"; }
}

s1-auto() {
  new_target s1a; new_attacker s1a; auto_block yes
  t0=$(date +%s); reached=$(attack 30); t1=$(date +%s)
  [ "$(finding_for "$IP")" -ge 1 ] && ok "finding: SSH brute force from $IP" || bad "no finding for $IP"
  in_set "$IP" && ok "$IP in nftables set inet antodon in4 (automatic, no model)" || bad "$IP not blocked: $(T nft list set inet antodon in4 2>&1 | tr '\n' ' ')"
  [ "$reached" -lt 30 ] && ok "only $reached of 30 attempts reached sshd ($((t1-t0)) s)" || bad "all 30 attempts reached sshd"
  after=$(attack 3); [ "$after" -eq 0 ] && ok "attempts after the block are dropped" || bad "$after attempts got through after the block"
  T antodon verify-audit | grep -q "intact" && api "http://127.0.0.1:9440/api/v1/audit?limit=1000" | grep -q '"action.executed"' \
    && ok "audit: action.executed recorded, chain intact" || bad "audit"
}

s1-approve() {
  new_target s1p; new_attacker s1p
  attack 25 >/dev/null
  [ "$(finding_for "$IP")" -ge 1 ] && ok "finding: SSH brute force from $IP" || bad "no finding"
  if in_set "$IP"; then bad "blocked without approval"; else ok "not blocked: waiting for the owner"; fi
  A=$(T antodon status | grep -oE 'appr_[0-9a-f]+' | head -1)
  [ -n "$A" ] && ok "approval $A pending" || { bad "no pending approval"; return; }
  T antodon approve "$A" | grep -q executed && in_set "$IP" && ok "antodon approve $A: blocked" || bad "approve did not block"
}

kill-switch() {
  new_target ks; new_attacker ks; auto_block yes
  T antodon kill-switch on >/dev/null
  attack 25 >/dev/null
  [ "$(finding_for "$IP")" -ge 1 ] && ok "finding: SSH brute force" || bad "no finding"
  if in_set "$IP"; then bad "blocked with the kill switch on"; else ok "kill switch on: no automatic block"; fi
  T antodon status | grep -qE 'approvals waiting [1-9]' && ok "the block waits for approval instead" || bad "no approval"
}

lockout() {
  new_target lo; auto_block yes
  # the attacker's address also holds the owner's live SSH session
  new_attacker lo
  docker exec -d "$ATT" sshpass -p Owner-Pass-1 ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null owner@target sleep 300
  wait_for 15 'T ss -tn state established "( sport = :22 )" | grep -q "$IP"' || bad "owner session not up"
  sleep 35   # older than the lab's LoginGraceTime (30 s): an authenticated session
  docker exec "$ATT" bash -c 'for i in $(seq 1 25); do sshpass -p wrong ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o ConnectTimeout=3 -o PreferredAuthentications=password -o PubkeyAuthentication=no victim@target true 2>/dev/null; done; true'
  [ "$(finding_for "$IP")" -ge 1 ] && ok "finding: SSH brute force from the owner's address" || bad "no finding"
  if in_set "$IP"; then bad "the owner's live session address was blocked"; else ok "not blocked: lock-out protection"; fi
  api "http://127.0.0.1:9440/api/v1/audit?limit=1000" | grep -q '"action.failed"' && ok "audit: the refused action recorded" || bad "no action.failed"
  T ss -tn state established "( sport = :22 )" | grep -q "$IP" && ok "the owner's session is still up" || bad "owner session cut"
}

expiry() {
  new_target ex; IP=198.51.100.99
  T python3 -c '
import json, socket
s = socket.socket(socket.AF_UNIX); s.connect("/run/antodon/helper.sock")
s.sendall(json.dumps({"id": 1, "action": "block_ip", "params": {"ip": "'$IP'", "ttl_s": 60}}).encode() + b"\n")
print(s.recv(4096).decode().strip())' | grep -q '"ok":true' || bad "block through the helper"
  in_set "$IP" && ok "blocked for 60 s" || bad "not in the set"
  T pkill -f "antodon-helper serve"; T pkill -u _antodon || true
  # the VM takes a few seconds to stop after SIGTERM
  if wait_for 20 '! T pgrep -f "antodon-helper serve|beam.smp" >/dev/null'; then ok "node and helper stopped"; else bad "services still running"; fi
  sleep 50; in_set "$IP" && ok "still blocked at 52 s, nothing running" || bad "gone too early"
  if sleep 15; in_set "$IP"; then bad "still blocked after the TTL"; else ok "gone after 60 s: the kernel expired it (E5)"; fi
}

signals() {   # E2: the six agents report their signals; E3: a range alert from real telemetry
  new_target sg; new_attacker sg
  six='api "http://127.0.0.1:9440/api/v1/devices" | python3 -c "
import json,sys; d=json.load(sys.stdin); ids={x.get(\"device\", x.get(\"id\")) for x in d.get(\"devices\", [])}
sys.exit(0 if {\"ssh\",\"accounts\",\"os-linux\",\"network\",\"firewall\",\"packages\"} <= ids else 1)"'
  if wait_for 150 "$six"; then ok "all six components report their signals"; else bad "signals missing: $(api http://127.0.0.1:9440/api/v1/devices | head -c 300)"; fi
  attack 25 >/dev/null
  range='api "http://127.0.0.1:9440/api/v1/alerts?status=all&instance=ssh" | grep -q "\"metric:auth_failed_per_min\""'
  if wait_for 400 "$range"; then ok "range alert: ssh auth_failed_per_min out of its normal range (real telemetry)"
  else bad "no range alert for auth_failed_per_min"; fi
  if [ "$(finding_for "$IP")" -ge 1 ]; then ok "and the rule's finding beside it"; else bad "no rule finding"; fi
}

ioc() {   # E3: a threat-list hit from live telemetry: the target calls a "C2" address
  C2="antodon-lab-c2-$RUN"
  docker run -d --name "$C2" --network "$NET" --entrypoint python3 "antodon-lab-target:$R" -c '
import socket, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("", 8443)); s.listen(8)
while True:
    c, _ = s.accept(); time.sleep(40); c.close()' >/dev/null
  C2IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$C2")
  mkdir -p "$CTX/ioc.d"
  printf '{"source": "Antodon lab", "licence": "CC0-1.0", "indicators": [{"type": "ip", "value": "%s", "confidence": 90, "tags": ["lab_c2"]}]}\n' "$C2IP" > "$CTX/ioc.d/lab.json"
  new_target ioc "$CTX/ioc.d"
  api "http://127.0.0.1:9440/api/v1/overview" | grep -q '"indicators":6' && ok "the owner's list in /etc/antodon/ioc.d loaded (6 indicators)" || bad "owner list not loaded"
  docker exec -d "$TGT" python3 -c "import socket, time; s = socket.create_connection(('$C2IP', 8443)); time.sleep(35)"
  hit='api "http://127.0.0.1:9440/api/v1/findings" | grep -q "Known bad indicator (Antodon lab)"'
  if wait_for 60 "$hit"; then ok "finding: outbound connection to the listed address $C2IP (live telemetry)"; else bad "no IOC finding"; fi
}

restart() {   # no event lost or doubled across a node restart (journald cursor)
  new_target rs; new_attacker rs
  attack 10 >/dev/null
  wait_for 20 'T pgrep -x beam.smp >/dev/null' || true
  # as systemd stops it: SIGTERM, a graceful stop, SIGKILL after 60 s; never two nodes at once
  T pkill -u _antodon -x beam.smp || true
  if ! wait_for 60 '! T pgrep -x beam.smp >/dev/null'; then
    echo "  note node still up 60 s after SIGTERM: SIGKILL"; T pkill -9 -u _antodon -x beam.smp || true
  fi
  wait_for 10 '! T pgrep -x beam.smp >/dev/null' && ok "node stopped" || { bad "node did not stop"; return; }
  T sh -c 'setpriv --reuid=_antodon --regid=_antodon --init-groups env -i PATH=/usr/bin:/bin HOME=/var/lib/antodon \
           /usr/lib/antodon/bin/antodon-start >>/tmp/node.log 2>&1 &'
  wait_for 90 'T curl -sf http://127.0.0.1:9440/health >/dev/null 2>&1' && ok "node restarted" || { bad "node did not come back"; return; }
  attack 10 >/dev/null
  sleep 15
  journal=$(T sh -c "journalctl -t sshd -q --no-pager -o cat | grep -c 'Failed password for victim from $IP'")
  stored=$(api "http://127.0.0.1:9440/api/v1/events?ip=$IP&minutes=60&limit=500&text=Failed" | python3 -c "
import json,sys; print(sum(1 for e in json.load(sys.stdin)['events'] if e.get('message','').startswith('Failed password for victim')))")
  if [ "$journal" -eq "$stored" ] && [ "$journal" -ge 20 ]; then ok "$journal failed logins in the journal, $stored stored: none lost or doubled across the restart"
  else
    bad "journal $journal, stored $stored"
    # which ones: the sshd source ports of each
    T sh -c "journalctl -t sshd -q --no-pager -o short-unix | grep 'Failed password for victim from $IP' | grep -oE 'port [0-9]+' | sort" > "$CTX/j.txt"
    api "http://127.0.0.1:9440/api/v1/events?ip=$IP&minutes=60&limit=500&text=Failed" | python3 -c "
import json,sys
for e in json.load(sys.stdin)['events']:
    m = e.get('message','')
    if m.startswith('Failed password for victim'): print('port', m.split(' port ')[1].split()[0])" | sort > "$CTX/s.txt"
    echo "  missing: $(comm -23 "$CTX/j.txt" "$CTX/s.txt" | tr '\n' ' ')"
    T sh -c "journalctl -t sshd -q --no-pager -o short-precise | grep -E 'Failed password for victim' | head -25" | cut -c1-110
    T sh -c 'grep -hE "collect_journald|evstore|backfill" /tmp/node.log | cut -c1-200 | tail -6'
  fi
  if [ "$(finding_for "$IP")" -ge 1 ]; then ok "the brute force (10 + 10 attempts) is still found across the restart"
  else echo "  NOTE the brute force across the restart is not found: correlation state starts empty after a restart"; fi
}

for R in "${RELEASES[@]}"; do
  for S in "${SCEN[@]}"; do
    echo "== Ubuntu $R: $S"
    $S || true
    # LAB_DEBUG=1: what the node and helper said about findings and actions
    if [ "${LAB_DEBUG:-}" = 1 ] && [ -n "${TGT:-}" ]; then
      docker exec "$TGT" sh -c 'grep -hE "detect_findings|respond|approvals|lockout|error" /tmp/node.log | cut -c1-260 | tail -15; tail -5 /tmp/helper.log' || true
    fi
    docker ps -aq --filter "name=-$RUN" | xargs -r docker rm -f >/dev/null
  done
done
[ "$FAILED" -eq 0 ] && echo "lab: all passed" || { echo "lab: FAILED"; exit 1; }
