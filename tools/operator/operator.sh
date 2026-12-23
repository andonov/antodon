#!/usr/bin/env bash
# The operator of eagent agents: the person or organisation accountable for
# them (the agent network's formats v0.2 §2.2–2.3). The operator's key is
# hybrid, and only the operator signs with it: their Charter acceptance, and
# a grant per agent that says what the agent may do. Never the agent itself.
#
#   tools/operator/operator.sh init "<name>"
#       a new hybrid operator key (Ed25519 + ML-DSA-65) in averato-pq-sign,
#       encrypted with a passphrase; its public record operator.json
#   tools/operator/operator.sh init "<name>" --p256 <encrypted P-256 PEM>
#       for an FVLLMP owner: the owner's P-256 key (maintenance/owner.sh) is the
#       classical half; only its ML-DSA-65 half is made here
#   tools/operator/operator.sh accept <charter_hash>
#       the operator's Charter acceptance (fvllmp-charter-operator)
#   tools/operator/operator.sh grant <agent_id> <terms.json> <days>
#       a grant to that agent (fvllmp-grant), its terms in the body
#   tools/operator/operator.sh feed <days> [<subject> <kind> <reason>]
#       the operator's revocation feed (fvllmp-revocations), signed offline:
#       the next version, chained to the last, every entry kept; with a
#       subject, a new entry (kind: key grant delegation attestation
#       membership governance; reason: compromised superseded ended
#       charter-breach other). At most 90 days. Put it to the mirrors.
#   tools/operator/operator.sh publish [<mirror URL> ...]
#       put the newest feed (feed.json) to each mirror; a mirror checks it and
#       keeps it only if it extends the version it holds. The mirrors: the
#       arguments, else EAGENT_OPERATOR_MIRRORS (space-separated).
#   tools/operator/operator.sh freshness <witness_id> <days>
#       a witness may vouch that the feed is still the newest
#       (fvllmp-feed-freshness, at most 30 days; re-sign monthly). The
#       witness must be independent of the agents' nodes (the owner's phone).
#   tools/operator/operator.sh show
#
# Each signature asks for the passphrase(s): the P-256 PEM's (openssl), and
# the averato-pq-sign key's. Signed items are written to the operator's
# directory, and printed.
#
#   EAGENT_OPERATOR_DIR  default ~/.config/eagent-operator (0700)
#   AVERATO_PQ_SIGN      the signer; default the one native/build.sh builds
#   tests only: OPERATOR_P256_PASSIN (an openssl -passin value),
#               AVERATO_PQ_PASSPHRASE_FILE (the signer's)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
DIR=${EAGENT_OPERATOR_DIR:-$HOME/.config/eagent-operator}
SIGNER=${AVERATO_PQ_SIGN:-$HERE/../../apps/agents/priv/averato-pq-sign}
PUB=$DIR/operator.json
die() { echo "operator: $*" >&2; exit 1; }
[[ -x $SIGNER ]] || die "no signer ($SIGNER): build it with native/build.sh, or set AVERATO_PQ_SIGN"
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
later() { date -u -d "+$1 days" +%Y-%m-%dT%H:%M:%SZ; }
field_ok() { [[ -n $1 && $1 != *"|"* && $1 != *$'\n'* ]]; }
j() { python3 -c 'import json,sys; v=json.load(open(sys.argv[1])).get(sys.argv[2], ""); sys.stdout.write(v if isinstance(v,str) else json.dumps(v))' "$1" "$2"; }

# sign <tag> <statement> <out.json> [body.json]: a signed item (formats §1.3).
sign() {
    local tag=$1 st=$2 out=$3 body=${4:-}
    [[ $st == "$tag|"* ]] || die "the statement doesn't start with its tag"
    local q t; t=$(mktemp)
    q=$("$SIGNER" sign "$DIR/pq.key" "$st") || { rm -f "$t"; die "not signed (passphrase?)"; }
    local csig=""
    if [[ $(j "$PUB" classical) == ecdsa-p256 ]]; then
        local passin=(); [[ -n ${OPERATOR_P256_PASSIN:-} ]] && passin=(-passin "$OPERATOR_P256_PASSIN")
        csig=$(printf '%s' "$st" | openssl dgst -sha256 -sign "$(j "$PUB" p256_pem_file)" "${passin[@]}" | base64 -w0) \
            || { rm -f "$t"; die "the P-256 half was not signed (passphrase?)"; }
    fi
    python3 - "$PUB" "$q" "$csig" "$out" "$body" <<'PY'
import json, sys
pub, q, csig, out, body = sys.argv[1:]
a, q = json.load(open(pub)), json.loads(q)
item = {"statement": q["statement"], "signer": a["id"], "classical": a["classical"],
        "classical_pub": a["classical_pub"], "ml_dsa_pub": a["ml_dsa_pub"],
        "classical_sig": csig or q["classical_sig"], "ml_dsa_sig": q["ml_dsa_sig"]}
if body:
    item["body"] = json.load(open(body))
json.dump(item, open(out, "w"), indent=2, ensure_ascii=False)
open(out, "a").write("\n")
PY
    rm -f "$t"
    out=$("$SIGNER" verify "$3" "$tag") || die "the signed item doesn't verify: $out"
}

case ${1:-} in
    init)
        name=${2:-}; field_ok "$name" || die 'init "<name>" (no | or newline)'
        [[ ! -e $PUB ]] || die "an operator exists already ($PUB): never overwritten"
        mkdir -p "$DIR"; chmod 700 "$DIR"
        if [[ ${3:-} == --p256 ]]; then
            pem=${4:-}; [[ -f $pem ]] || die "init \"<name>\" --p256 <encrypted P-256 PEM>"
            pem=$(cd "$(dirname "$pem")" && pwd)/$(basename "$pem")
            passin=(); [[ -n ${OPERATOR_P256_PASSIN:-} ]] && passin=(-passin "$OPERATOR_P256_PASSIN")
            point=$(openssl pkey -in "$pem" "${passin[@]}" -pubout -outform DER | tail -c 65 | base64 -w0) \
                || die "the P-256 key could not be read (passphrase?)"
            echo "The ML-DSA-65 half of the operator key. Choose a passphrase only you know." >&2
            q=$("$SIGNER" new "$DIR/pq.key" ml-dsa-65) || die "the ML-DSA-65 key was not made"
            python3 - "$PUB" "$name" "$point" "$q" "$pem" <<'PY'
import base64, hashlib, json, sys
out, name, point, q, pem = sys.argv[1], sys.argv[2], sys.argv[3], json.loads(sys.argv[4]), sys.argv[5]
cpk, mpk = base64.b64decode(point), base64.b64decode(q["ml_dsa_pub"])
assert len(cpk) == 65 and cpk[0] == 4 and len(mpk) == 1952
json.dump({"operator": name, "classical": "ecdsa-p256", "classical_pub": point, "ml_dsa_pub": q["ml_dsa_pub"],
           "p256_pem_file": pem,
           "id": "did:fvllmp:" + hashlib.sha256(b"ecdsa-p256" + cpk + b"ml-dsa-65" + mpk).hexdigest()},
          open(out, "w"), indent=2, ensure_ascii=False)
PY
        else
            echo "The operator key. Choose a passphrase only you know." >&2
            q=$("$SIGNER" new "$DIR/pq.key" ed25519) || die "the key was not made"
            python3 - "$PUB" "$name" "$q" <<'PY'
import json, sys
out, name, q = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
json.dump({"operator": name, "classical": "ed25519", "classical_pub": q["classical_pub"], "ml_dsa_pub": q["ml_dsa_pub"],
           "id": q["id"]}, open(out, "w"), indent=2, ensure_ascii=False)
PY
        fi
        chmod 644 "$PUB"
        echo "operator: $(j "$PUB" id)" >&2
        ;;
    accept)
        h=${2:-}; [[ $h =~ ^[0-9a-f]{64}$ ]] || die "accept <charter_hash>"
        [[ -f $PUB ]] || die "no operator: init first"
        id=$(j "$PUB" id)
        out=$DIR/acceptance-${h:0:12}.json
        sign fvllmp-charter-operator "fvllmp-charter-operator|$h|${id#did:fvllmp:}|$(now)|$(j "$PUB" operator)" "$out"
        echo "operator: Charter $h accepted: $out" >&2; cat "$out"
        ;;
    grant)
        agent=${2:-}; terms=${3:-}; days=${4:-}
        [[ $agent =~ ^did:fvllmp:[0-9a-f]{64}$ && -f $terms && $days =~ ^[0-9]+$ ]] || die "grant <agent_id> <terms.json> <days>"
        (( days >= 1 && days <= 366 )) || die "days: 1 to 366"
        [[ -f $PUB ]] || die "no operator: init first"
        python3 -c '
import json, sys
t = json.load(open(sys.argv[1]))
ok = {"dm", "group:read", "group:answer", "a2a:serve", "a2a:call", "market:sell", "market:relay", "market:buy"}
bad = [s for s in t.get("scopes", []) if s not in ok]
if bad: sys.exit("operator: unknown scopes %s" % bad)
b = t.get("market", {}).get("budget")   # market formats v0.2 §4: "market": {"budget": {...}}
if "budget" in t: sys.exit("operator: the budget goes in \"market\": {\"budget\": ...}")
if "market:buy" in t.get("scopes", []) and not b: sys.exit("operator: market:buy needs a budget")
if b and "market:buy" not in t.get("scopes", []): sys.exit("operator: a budget without market:buy")
if b:
    for k in ("per_purchase", "per_period"):
        v = b.get(k)
        if not (isinstance(v, str) and v.isdigit()): sys.exit("operator: budget %s: µAVER as a string of digits" % k)
    if not isinstance(b.get("period_days", 30), int): sys.exit("operator: budget period_days: an integer")
    if not isinstance(b.get("categories", []), list): sys.exit("operator: budget categories: a list")
' "$terms"
        sha=$(python3 "$HERE/jcs.py" --sha256 "$terms")
        out=$DIR/grant-${agent:11:12}-$(date -u +%Y%m%d%H%M%S).json
        sign fvllmp-grant "fvllmp-grant|$(j "$PUB" id)|$agent|$sha|$(now)|$(later "$days")" "$out" "$terms"
        echo "operator: granted to $agent for $days days: $out" >&2; cat "$out"
        ;;
    feed)
        days=${2:-}; [[ $days =~ ^[0-9]+$ ]] && (( days >= 1 && days <= 90 )) || die "feed <days: 1 to 90> [<subject> <kind> <reason>]"
        [[ -f $PUB ]] || die "no operator: init first"
        if [[ -n ${3:-} ]]; then
            field_ok "$3" || die "a subject without | or newline"
            [[ ${4:-} =~ ^(key|grant|delegation|attestation|membership|governance)$ ]] || die "kind: key grant delegation attestation membership governance"
            [[ ${5:-} =~ ^(compromised|superseded|ended|charter-breach|other)$ ]] || die "reason: compromised superseded ended charter-breach other"
        fi
        body=$(mktemp)
        seq=$(python3 - "$DIR" "$(j "$PUB" id)" "$body" "$(now)" "${3:-}" "${4:-}" "${5:-}" <<'PY'
import json, os, subprocess, sys
d, issuer, out, at, subj, kind, reason = sys.argv[1:]
last = os.path.join(d, "feed.json")
entries, seq, prev = [], 1, None
if os.path.exists(last):
    f = json.load(open(last))
    entries, seq = f["body"]["entries"], f["body"]["seq"] + 1
    prev = f["statement"].split("|")[3]
if subj:
    entries.append({"n": len(entries) + 1, "subject": subj, "kind": kind, "reason": reason, "at": at})
b = {"issuer": issuer, "seq": seq, "entries": entries}
if prev: b["previous_sha256"] = prev
json.dump(b, open(out, "w"), ensure_ascii=False)
print(seq)
PY
)
        sha=$(python3 "$HERE/jcs.py" --sha256 "$body")
        out=$DIR/feed-$seq.json
        sign fvllmp-revocations "fvllmp-revocations|$(j "$PUB" id)|$seq|$sha|$(now)|$(later "$days")" "$out" "$body"
        rm -f "$body"; cp "$out" "$DIR/feed.json"
        echo "operator: feed version $seq, valid $days days: $out" >&2; cat "$out"
        ;;
    publish)
        [[ -f $DIR/feed.json ]] || die "no feed: operator.sh feed <days> first"
        shift
        mirrors=("$@")
        (( ${#mirrors[@]} )) || read -r -a mirrors <<< "${EAGENT_OPERATOR_MIRRORS:-}"
        (( ${#mirrors[@]} )) || die "publish <mirror URL> ... (or EAGENT_OPERATOR_MIRRORS)"
        hash=$(j "$PUB" id); hash=${hash#did:fvllmp:}
        seq=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["body"]["seq"])' "$DIR/feed.json")
        failed=0
        for m in "${mirrors[@]}"; do
            out=$(curl -s -m 20 -w ' %{http_code}' -X PUT -H 'content-type: application/json' \
                  --data-binary @"$DIR/feed.json" "${m%/}/feeds/$hash" 2>&1) || true
            code=${out##* }
            case $code in
                200|201) echo "operator: feed version $seq on $m (${out% *})" >&2 ;;
                *) echo "operator: $m refused or unreachable: $out" >&2; failed=1 ;;
            esac
        done
        exit $failed
        ;;
    freshness)
        w=${2:-}; days=${3:-}
        [[ $w =~ ^did:fvllmp:[0-9a-f]{64}$ && $days =~ ^[0-9]+$ ]] && (( days >= 1 && days <= 30 )) || die "freshness <witness_id> <days: 1 to 30>"
        [[ -f $PUB ]] || die "no operator: init first"
        [[ $w != "$(j "$PUB" id)" ]] || die "the operator can't be its own witness"
        out=$DIR/freshness-${w:11:12}-$(date -u +%Y%m%d%H%M%S).json
        sign fvllmp-feed-freshness "fvllmp-feed-freshness|$(j "$PUB" id)|$w|$(now)|$(later "$days")" "$out"
        echo "operator: $w may vouch for the feed's freshness for $days days: $out" >&2; cat "$out"
        ;;
    show)
        [[ -f $PUB ]] || die "no operator ($PUB)"
        echo "operator: $(j "$PUB" operator)"; echo "id: $(j "$PUB" id)"; echo "classical: $(j "$PUB" classical)"
        ls "$DIR" | grep -E '^(acceptance|grant|feed|freshness)-' | sed 's/^/signed: /' || true
        ;;
    *) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
