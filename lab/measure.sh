#!/bin/bash
# SPDX-FileCopyrightText: 2026 The Antodon authors
# SPDX-License-Identifier: Apache-2.0
#
# The footprint and load measurements of R0 (plan §6.4), on the installed
# package in a target container limited to 2 cores and, like antodon.service's
# MemoryMax, 1 GB (LAB_MEMORY overrides):
#   lab/measure.sh footprint [MINUTES]   E6: idle with the six agents; RSS of
#                                        node + helper and CPU, every 30 s
#                                        (target: < 400 MB, < 2 % of one core)
#   lab/measure.sh load [RATE] [MINUTES] E7: RATE syslog lines/s into journald
#                                        (default 2000 for 10 min); lines sent
#                                        against events stored, lost, busy
# The target image is lab/run.sh's (antodon-lab-target:24.04).
set -euo pipefail
MODE=$1; shift
IMG=${LAB_IMAGE:-antodon-lab-target:24.04}
NAME=antodon-measure-$$
# on failure, say why before the container goes: killed for memory? the node's last words?
report() {
  rc=$?
  if [ "$rc" -ne 0 ] && docker inspect "$NAME" >/dev/null 2>&1; then
    echo "-- container: $(docker inspect -f 'status={{.State.Status}} oom_killed={{.State.OOMKilled}}' "$NAME")"
    docker exec "$NAME" sh -c 'pgrep -a beam.smp >/dev/null && echo "node running" || echo "node NOT running"; tail -5 /tmp/node.log' 2>&1 | cut -c1-300 || true
    dmesg 2>/dev/null | grep -i "out of memory\|oom-kill" | tail -3 || true
  fi
  docker rm -f "$NAME" >/dev/null 2>&1 || true
}
trap report EXIT
docker run -d --init --name "$NAME" --cpus 2 --memory "${LAB_MEMORY:-1g}" --network none --cap-add NET_ADMIN "$IMG" >/dev/null
for i in $(seq 1 120); do docker exec "$NAME" curl -sf http://127.0.0.1:9440/health >/dev/null 2>&1 && break; sleep 1; done
sleep 30   # first start: agents made, content loaded
# measure nothing without the node (a first E6 run sampled only journalctl
# and the helper, 23 MB: the node was not running and nothing said so)
node_up() { docker exec "$NAME" pgrep -x beam.smp >/dev/null; }
node_rss() { docker exec "$NAME" sh -c 'awk "/^(VmRSS|VmSwap)/{s += \$2} END {print s}" /proc/$(pgrep -x beam.smp)/status'; }
if ! node_up || ! docker exec "$NAME" curl -sf http://127.0.0.1:9440/health >/dev/null; then
  echo "the node is not running: nothing to measure"; docker exec "$NAME" tail -20 /tmp/node.log; exit 1
fi
api() { docker exec "$NAME" sh -c "curl -sf -H \"Authorization: Bearer \$(cat /etc/antodon/cli.token)\" http://127.0.0.1:9440$1"; }
# Memory (kB: resident plus swapped, so a host short of memory that swaps
# idle pages out does not make Antodon look smaller) and CPU seconds of
# Antodon's processes: the node (beam.smp), its journalctl and the helper
# (not journald, sshd or the load generator)
sample() { docker exec "$NAME" sh -c '
  pids="$(pgrep -x beam.smp) $(pgrep -u _antodon -x journalctl) $(pgrep -f "^/usr/lib/antodon/bin/antodon-helper serve")"
  rss=0; cpu=0
  for p in $pids; do
    rss=$((rss + $(awk "/^(VmRSS|VmSwap)/{s += \$2} END {print s}" /proc/$p/status)))
    cpu=$((cpu + $(ps -o cputimes= -p $p)))
  done; echo "$rss $cpu"'; }

case "$MODE" in
footprint)
  MIN=${1:-60}; read -r r0 t0 <<<"$(sample)"; s0=$(date +%s); max=$r0
  echo "footprint: $MIN min idle, node + journalctl + helper; start RSS $((r0/1024)) MB (node $(( $(node_rss) / 1024 )) MB)"
  for i in $(seq 1 $((MIN * 2))); do
    sleep 30
    node_up || { echo "the node stopped after $((i/2)) min"; docker exec "$NAME" tail -20 /tmp/node.log; exit 1; }
    read -r r t <<<"$(sample)"; [ "$r" -gt "$max" ] && max=$r
    [ $((i % 20)) -eq 0 ] && echo "  $((i/2)) min: RSS $((r/1024)) MB (node $(( $(node_rss) / 1024 )) MB)"
  done
  s1=$(date +%s); read -r r1 t1 <<<"$(sample)"
  cpu=$(python3 -c "print(f'{100*($t1-$t0)/($s1-$s0):.2f}')")
  echo "E6: RSS max $((max/1024)) MB (end $((r1/1024)) MB, target < 400); CPU $cpu % of one core over $(( (s1-s0)/60 )) min (target < 2)"
  [ $((max/1024)) -lt 400 ] && python3 -c "import sys; sys.exit(0 if $cpu < 2 else 1)" && echo "E6: pass" || { echo "E6: FAIL"; exit 1; }
  ;;
load)
  RATE=${1:-2000}; MIN=${2:-10}; N=$((RATE * MIN * 60))
  before=$(api /api/v1/overview | python3 -c "import json,sys; print(json.load(sys.stdin)['events']['counts'].get('stored',0))")
  echo "load: $RATE lines/s for $MIN min ($N lines) into journald; stored before: $before"
  read -r _ t0 <<<"$(sample)"; s0=$(date +%s)
  # memory over the run, every 30 s
  ( while docker inspect "$NAME" >/dev/null 2>&1; do
      echo "  $(( $(date +%s) - s0 )) s: $(docker stats --no-stream --format '{{.MemUsage}} {{.CPUPerc}}' "$NAME" 2>/dev/null)"
      sleep 30; done ) &
  WATCH=$!
  # sshd-like failed logins from many addresses, paced per second
  docker exec "$NAME" python3 -c "
import socket, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM); s.connect('/dev/log')
rate, total, sent = $RATE, $N, 0
start = time.time()
while sent < total:
    for _ in range(rate // 10):
        i = sent; sent += 1
        s.send(('<38>sshd[4242]: Failed password for invalid user u%d from 10.%d.%d.%d port %d ssh2'
                % (i % 997, (i >> 16) & 255, (i >> 8) & 255, i & 255, 1024 + i % 60000)).encode())
    lag = start + sent / rate - time.time()
    if lag > 0: time.sleep(lag)
print('sent', sent, 'in', round(time.time() - start, 1), 's')"
  s1=$(date +%s)
  kill "$WATCH" 2>/dev/null || true
  # let the collector and the store catch up
  for i in $(seq 1 120); do
    stored=$(api /api/v1/overview | python3 -c "import json,sys; c=json.load(sys.stdin)['events']['counts']; print(c.get('stored',0), c.get('lost',0), c.get('busy',0), c.get('invalid',0))")
    set -- $stored; [ $(( $1 - before )) -ge "$N" ] && break; sleep 2
  done
  read -r _ t1 <<<"$(sample)"; read -r st lost busy inval <<<"$stored"
  journal=$(docker exec "$NAME" sh -c "journalctl -t sshd -q --no-pager -o cat | grep -c 'Failed password for invalid user u'")
  echo "E7: sent $N, in the journal $journal, stored $((st - before)), lost $lost, busy $busy, invalid $inval; CPU $(python3 -c "print(f'{100*($t1-$t0)/max(1,$(date +%s)-$s0):.0f}')") % of one core (node, journalctl, helper)"
  [ $((st - before)) -ge "$journal" ] && [ "$lost" -eq 0 ] && echo "E7: pass (every journal line stored)" || { echo "E7: FAIL"; exit 1; }
  ;;
*) echo "usage: lab/measure.sh footprint [MINUTES] | load [RATE] [MINUTES]"; exit 2;;
esac
