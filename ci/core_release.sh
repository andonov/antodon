#!/usr/bin/env bash
# ci/core_release.sh: eAgent's core release (eagent_core) has no domain and none of the
# optional apps (model selection included), and serves without them. Checks:
#   1. the release has none of their apps;
#   2. booted, it serves; /commerce/ and /averato-agent/ need a token (no extension made
#      them public); the NCM API is not there;
#   3. inside the node, no extension is registered and no domain's module can be found.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
rebar3 release -n eagent_core > /dev/null
REL="$ROOT/_build/default/rel/eagent_core"

fail=0
for app in commerce market averato sandbox ncm mqtt_bridge model_select files; do
    if ls "$REL/lib" | grep -q "^$app-"; then echo "FAIL the core release has $app"; fail=1; fi
done
[[ $fail == 0 ]] && echo "ok   the core release has no domain and no optional app"

TMP="$(mktemp -d)"
PORT="${CORE_PORT:-18098}"
TOKEN="core-$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
NODE="eagent_core_ci_$$@127.0.0.1"
B="http://127.0.0.1:$PORT"
export RELEASE_COOKIE="core-ci-$$"
# the node's name for eval: replaced, or added (a product's vm.args may have
# none: Antodon's node runs without distribution)
{ grep -v -E '^-s?name ' config/vm.args; echo "-name $NODE"; } > "$TMP/vm.args"
cleanup() { [[ -n "${PID:-}" ]] && kill "$PID" 2>/dev/null; wait "${PID:-}" 2>/dev/null || true; rm -rf "$TMP"; }
trap cleanup EXIT
VMARGS_PATH="$TMP/vm.args" AGENTS_PORT="$PORT" AGENTS_API_TOKEN="$TOKEN" AGENTS_DATA_DIR="$TMP/data" \
EAGENT_RUN_DIR="$TMP/run" MQTT_ENABLED=false VLLM_BASE_URL="http://127.0.0.1:9/v1" \
    "$REL/bin/eagent_core" foreground > "$TMP/node.log" 2>&1 &
PID=$!
for _ in $(seq 1 90); do
    curl -sf "$B/api/health" > /dev/null && break
    kill -0 "$PID" 2>/dev/null || { echo "FAIL the core release exited:"; tail -40 "$TMP/node.log"; exit 1; }
    sleep 1
done

check() {   # expected-status path [token]
    local auth=(); [[ -n "${3:-}" ]] && auth=(-H "Authorization: Bearer $3")
    local got; got=$(curl -s -o /dev/null -w '%{http_code}' "${auth[@]}" "$B$2")
    if [[ "$got" == "$1" ]]; then echo "ok   $got $2"; else echo "FAIL $2: $got, expected $1"; fail=1; fi
}
check 200 /api/health
check 200 /api/profiles "$TOKEN"
check 401 /commerce/shop
check 401 /averato-agent/v1/agents/a
check 404 /api/ncm "$TOKEN"
# commerce's dashboard route is not there: the core's /api/eagents/:what answers, not commerce
got=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TOKEN" "$B/api/eagents/commerce")
if [[ "$got" != "200" ]]; then echo "ok   $got /api/eagents/commerce (not commerce's)"; else echo "FAIL /api/eagents/commerce served"; fail=1; fi

# inside: no extension registered, no domain's module on the code path
Inside=$(VMARGS_PATH="$TMP/vm.args" "$REL/bin/eagent_core" eval \
  '{eagent_ext:modules(), [M || M <- [eagent_commerce, eagent_market, eagent_averato, eagent_keyd, eagent_run_code, ncm, mqtt_client,
                                        llm_selector, model_selection_strategy, local_runtime_manager, cost_tracker,
                                        eagent_ext_files, eagent_files],
                               code:which(M) =/= non_existing]}.')
if [[ "${Inside// /}" == "{[],[]}" ]]; then echo "ok   no extension registered, no domain module found";
else echo "FAIL inside the node: $Inside"; fail=1; fi

[[ $fail == 0 ]] && echo "core release: ok" || { echo "core release: FAILED"; tail -20 "$TMP/node.log"; exit 1; }
