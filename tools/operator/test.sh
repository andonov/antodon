#!/usr/bin/env bash
# tools/operator/operator.sh with TEST keys and passphrases, in a temporary
# place: both kinds of operator key, an acceptance and a grant each, verified;
# and JCS agreeing between jcs.py and eagent's eagent_jcs.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$HERE/../.."
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
OP=$HERE/operator.sh
ok() { echo "ok: $*"; }; fail() { echo "FAIL: $*"; exit 1; }
printf 'test-only' > $T/pass; export AVERATO_PQ_PASSPHRASE_FILE=$T/pass
V1=9ec14806151afae3aa51a8861ca4788cfe39727d32c22fab8d1f92f30daae3eb
AGENT=did:fvllmp:$(printf 'a%.0s' {1..64})
cat > $T/terms.json <<'J'
{"class": "owner-agent", "scopes": ["dm", "group:read", "group:answer", "a2a:serve", "market:buy"],
 "budget": {"currency": "AVER", "per_purchase": "20", "per_period": "100", "period": "P1M"},
 "max_delegation_depth": 3, "approvers": [], "operator_accepts": "9ec14806151afae3aa51a8861ca4788cfe39727d32c22fab8d1f92f30daae3eb",
 "note": "Ünïcode ✓ 😀 ﬁ"}
J
for kind in ed25519 p256; do
    export EAGENT_OPERATOR_DIR=$T/$kind
    if [[ $kind == p256 ]]; then
        openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -aes-256-cbc -pass pass:test-p256 -out $T/owner.key 2>/dev/null
        export OPERATOR_P256_PASSIN=pass:test-p256
        bash $OP init "Test Owner" --p256 $T/owner.key 2>/dev/null
    else
        bash $OP init "Test Operator" 2>/dev/null
    fi
    [[ $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"][:11])' $EAGENT_OPERATOR_DIR/operator.json) == did:fvllmp: ]] && ok "$kind: init"
    bash $OP init "Again" 2>/dev/null && fail "$kind: a second init" || ok "$kind: never overwritten"
    bash $OP accept $V1 >/dev/null 2>&1 && ok "$kind: acceptance signed and verified"
    bash $OP grant $AGENT $T/terms.json 30 >/dev/null 2>&1 && ok "$kind: grant signed and verified"
    bash $OP grant $AGENT $T/terms.json 400 >/dev/null 2>&1 && fail "$kind: 400 days" || ok "$kind: at most 366 days"
done
printf 'wrong' > $T/pass
bash $OP grant $AGENT $T/terms.json 30 >/dev/null 2>&1 && fail "a wrong passphrase" || ok "a wrong passphrase refused"
printf 'test-only' > $T/pass
echo '{"scopes": ["market:buy"]}' > $T/nobudget.json
bash $OP grant $AGENT $T/nobudget.json 30 >/dev/null 2>&1 && fail "market:buy without a budget" || ok "market:buy needs a budget"
echo '{"scopes": ["root"]}' > $T/bad.json
bash $OP grant $AGENT $T/bad.json 30 >/dev/null 2>&1 && fail "an unknown scope" || ok "unknown scopes refused"
# JCS: jcs.py and eagent_jcs give the same bytes (UTF-16 key order, escaping)
P=$(python3 $HERE/jcs.py --sha256 $T/terms.json)
E=$(cd "$ROOT" && erl -noshell -pa _build/default/lib/agents/ebin -eval '{ok,B}=file:read_file("'$T/terms.json'"), io:format("~s",[eagent_jcs:sha256_hex(json:decode(B))]), halt().')
[[ $P == "$E" ]] && ok "JCS: jcs.py = eagent_jcs ($P)" || fail "JCS differs: $P / $E"
echo "all passed"
