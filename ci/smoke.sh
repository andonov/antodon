#!/usr/bin/env bash
# ci/smoke.sh — start the node as the image does (run.sh, what was built
# last) on a free port with throwaway data, and check that it serves:
#
# Where systemd user units can run, the node runs inside one with the
# production unit's system call settings (packaging/systemd/antodon.service:
# NoNewPrivileges, SystemCallFilter, ...): code that only fails in the
# sandbox fails here (the first knock deploy crash-looped on a refused
# chmod). SMOKE_SANDBOX=0 runs it bare.
# health, the API with a token (v1 and an earlier path), the OpenAPI
# description, /metrics, and 401 without a token. Stops the node after.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
PORT="${SMOKE_PORT:-18099}"
TOKEN="smoke-$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
B="http://127.0.0.1:$PORT"

UNIT="antodon-smoke-$$"
SANDBOX=0
if [[ "${SMOKE_SANDBOX:-1}" != 0 ]] && timeout 20 systemd-run --user --wait --quiet --collect true 2>/dev/null; then SANDBOX=1; fi
# (nothing in it may fail the run: under set -e a failing command here would turn
# a passing smoke test into exit 1, e.g. rm racing the stopped node's last files)
cleanup() {
    if [[ $SANDBOX == 1 ]]; then systemctl --user stop "$UNIT" 2>/dev/null || true; fi
    if [[ -n "${PID:-}" ]]; then kill "$PID" 2>/dev/null || true; wait "$PID" 2>/dev/null || true; fi
    rm -rf "$TMP" 2>/dev/null || { sleep 1; rm -rf "$TMP" 2>/dev/null || true; }
}
trap cleanup EXIT

ENV=(AGENTS_PORT="$PORT" AGENTS_API_TOKEN="$TOKEN" ANTODON_DATA_DIR="$TMP/data" ANTODON_RUN_DIR="$TMP/run"
     VLLM_BASE_URL="http://127.0.0.1:9/v1")
if [[ $SANDBOX == 1 ]]; then
    # the unit's system call settings (what a user unit can apply; users, mounts and
    # capabilities need the system manager)
    PROPS=()
    while IFS= read -r line; do PROPS+=(-p "$line"); done < <(grep -E '^(NoNewPrivileges|UMask|SystemCallFilter|SystemCallErrorNumber|SystemCallArchitectures|RestrictAddressFamilies|RestrictRealtime|RestrictSUIDSGID|LockPersonality|MemoryDenyWriteExecute)=' "$ROOT/packaging/systemd/antodon.service")
    SETENV=(); for e in "${ENV[@]}" PATH="$PATH" HOME="$HOME"; do SETENV+=(--setenv="$e"); done
    systemd-run --user --quiet --collect --pipe --wait --unit="$UNIT" --working-directory="$ROOT" "${PROPS[@]}" "${SETENV[@]}" \
        "$ROOT/run.sh" --no-build > "$TMP/node.log" 2>&1 < /dev/null &
    echo "ok   the node runs in a user unit with the production unit's system call settings (${#PROPS[@]} -p)"
else
    env "${ENV[@]}" "$ROOT/run.sh" --no-build > "$TMP/node.log" 2>&1 &
    echo "note the node runs without the unit's sandbox (no systemd user manager, or SMOKE_SANDBOX=0)"
fi
PID=$!

for _ in $(seq 1 60); do
    curl -sf "$B/api/health" > /dev/null && break
    kill -0 "$PID" 2>/dev/null || { echo "node exited:"; tail -40 "$TMP/node.log"; exit 1; }
    sleep 1
done

fail=0
check() {   # expected-status path [token]
    local auth=()
    [[ -n "${3:-}" ]] && auth=(-H "Authorization: Bearer $3")
    local got
    got=$(curl -s -o /dev/null -w '%{http_code}' "${auth[@]}" "$B$2")
    if [[ "$got" == "$1" ]]; then echo "ok   $got $2"; else echo "FAIL $got $2 (expected $1)"; fail=1; fi
}
check 200 /api/v1/health
# no model configured: health says so (VLLM_BASE_URL above points at port 9 on
# loopback, which is a configured but unreachable model)
if curl -s "$B/api/v1/health" | python3 -c 'import json,sys; sys.exit(0 if "configured" in json.load(sys.stdin)["model"] else 1)'; then
    echo "ok   health reports the model status"; else echo "FAIL health has no model status"; fail=1; fi
check 401 /api/v1/instances
check 200 /api/v1/instances "$TOKEN"
check 200 /api/profiles "$TOKEN"
check 200 /api/v1/openapi.json "$TOKEN"
check 200 /api/v1/alerts "$TOKEN"
check 200 /metrics "$TOKEN"
check 404 /api/v1/nothing "$TOKEN"
check 404 /api/v1/sandbox/examples "$TOKEN"   # the sandbox is not in the release: its extension, and so its routes, are not listed (eAgent 0.6.0)

# first start made the six component agents from their templates (made after
# the node answers: waited for, up to 30 s, so a busy machine is not a failure)
agents_ok=1
for _ in $(seq 1 30); do
  if curl -s -H "Authorization: Bearer $TOKEN" "$B/api/v1/instances" | python3 -c '
import json, sys
ids = sorted(i["id"] for i in json.load(sys.stdin)["profiles"])
want = sorted(["ssh", "accounts", "os-linux", "network", "firewall", "packages"])
sys.exit(0 if ids == want else (print("instances:", ids, file=sys.stderr) or 1))' 2>/dev/null; then agents_ok=0; break; fi
  sleep 1
done
if [ "$agents_ok" = 0 ]; then echo "ok   the six component agents exist"
else echo "FAIL component agents"; fail=1; fi

# the antodon command, through its wrapper, on the dev build
cli() { ANTODON_HOME="$ROOT/_build/default" ANTODON_URL="$B" ANTODON_CLI_TOKEN="$TOKEN" "$ROOT/packaging/bin/antodon" "$@"; }
if out=$(cli status 2>&1) && grep -q "^Antodon on " <<<"$out" && grep -q "open findings" <<<"$out"; then
    echo "ok   antodon status"; else echo "FAIL antodon status: $out"; fail=1; fi
if out=$(cli verify-audit 2>&1) && grep -q "Audit log intact" <<<"$out"; then
    echo "ok   antodon verify-audit"; else echo "FAIL antodon verify-audit: $out"; fail=1; fi
# (the status into a variable: grep -q in a pipe would cut the CLI off, and pipefail fails it)
if out=$(cli hold ssh --reason "smoke" 2>&1) && grep -q "Held: ssh" <<<"$out" && st=$(cli status 2>&1) && grep -q "held .*ssh: smoke" <<<"$st" \
   && out=$(cli release ssh 2>&1) && grep -q "Released: ssh" <<<"$out"; then
    echo "ok   antodon hold / release"; else echo "FAIL antodon hold: $out"; fail=1; fi
if ! out=$(cli frobnicate 2>&1) && grep -q "^usage: antodon" <<<"$out"; then
    echo "ok   antodon usage"; else echo "FAIL antodon usage: $out"; fail=1; fi

# the security console: its page, its API (the overview renders even with
# parts missing: no helper here), changes only as JSON
check 200 /antodon "$TOKEN"
# the Averato Messenger: its API takes only its own keys; the owner's chat with the host
check 401 /averato-agent/v1/agents/os-linux
# attackers recognised across addresses (none yet on a fresh node)
check 200 /api/v1/actors "$TOKEN"
# the configuration baseline answers (no helper here: its error says so)
check 200 /api/v1/posture "$TOKEN"
if out=$(cli messenger 2>&1) && grep -q "messenger pair <code>" <<<"$out"; then
    echo "ok   antodon messenger: no phone yet, how to pair"; else echo "FAIL antodon messenger: $out"; fail=1; fi
check 200 /antodon/antodon.js "$TOKEN"
check 401 /api/v1/overview
for p in overview findings firewall guard "events?minutes=5" audit; do check 200 "/api/v1/$p" "$TOKEN"; done
got=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $TOKEN" \
      -H 'content-type: application/x-www-form-urlencoded' --data 'rollback=true' "$B/api/v1/guard/kill_switch_on")
if [[ "$got" == 415 ]]; then echo "ok   415 a form post cannot change the guard"; else echo "FAIL $got form post to the guard"; fail=1; fi
if curl -s -X POST -H "Authorization: Bearer $TOKEN" -H 'content-type: application/json' -d '{}' "$B/api/v1/audit/verify" \
     | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d.get("ok") and d["records"] >= 2 else 1)'; then
    echo "ok   the console verifies the audit chain"; else echo "FAIL audit verify through the API"; fail=1; fi

# the audit log: running, detection content recorded, chain verified from
# outside while the node writes
if AUDIT_DIR="$TMP/data/audit" erl -noshell -pa "$ROOT/_build/default/lib/audit/ebin" -eval '
    D = os:getenv("AUDIT_DIR"),
    case audit_verify:dir(D) of
        {ok, #{records := N}} when N >= 2 ->
            {ok, L} = disk_log:open([{name, s}, {file, audit_log:file(D)}, {mode, read_only}]),
            {_, Rs} = disk_log:chunk(L, start),
            Acts = [A || #{action := A} <- Rs],
            true = lists:member(<<"detection.rules_loaded">>, Acts),
            true = lists:member(<<"detection.indicators_loaded">>, Acts),
            halt(0);
        Other -> io:format("~p~n", [Other]), halt(1)
    end.' 2>&1; then echo "ok   audit log verified, content loads recorded"
else echo "FAIL audit log"; fail=1; fi

# every log line is JSON
if ! python3 - "$TMP/node.log" <<'PY'
import json, sys
bad = [l for l in open(sys.argv[1]) if l.strip() and not l.startswith("==>") and not l.lstrip().startswith("{")]
for l in bad[:5]: print("not JSON:", l.rstrip()[:200])
sys.exit(1 if bad else 0)
PY
then fail=1; fi

# nothing crashed while starting (a process that dies at start may be restarted
# by its supervisor and go unseen by the checks above)
if grep -q '"msg":"crasher' "$TMP/node.log"; then
    echo "FAIL a process crashed:"; grep '"msg":"crasher' "$TMP/node.log" | head -3 | cut -c1-300; fail=1
else echo "ok   no process crashed"; fi
# in the sandbox, the filter really applies: the knock key's chmod is refused there
if [[ $SANDBOX == 1 ]]; then
    if grep -q 'a key pair made: .*(chmod: eperm)' "$TMP/node.log"; then echo "ok   the system call filter applies (chmod refused, as in production)"
    else echo "FAIL the sandbox did not apply (the knock key's chmod was not refused)"; fail=1; fi
fi

[[ $fail == 0 ]] && echo "smoke: ok" || { echo "smoke: FAILED"; tail -40 "$TMP/node.log"; exit 1; }
