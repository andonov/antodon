#!/usr/bin/env bash
# Checks a Charter release with nothing but python3 and openssl:
#   1. the Charter's identity, recomputed from its two files;
#   2. that the release's signed statement matches its record;
#   3. the authority's P-256 signature.
# The ML-DSA-65 half is checked once the shared component exists; until then
# a release is not complete as a hybrid release.
#   charter/verify.sh [release.json] [charter dir]
set -euo pipefail
cd "$(dirname "$0")"
REL=${1:-releases/9ec14806151afae3aa51a8861ca4788cfe39727d32c22fab8d1f92f30daae3eb.json}
DIR=${2:-v1}
j() { python3 -c 'import json,sys; v=json.load(open(sys.argv[1])).get(sys.argv[2], ""); sys.stdout.write(v if isinstance(v,str) else json.dumps(v))' "$1" "$2"; }
h=$(python3 charter_hash.py "$DIR")
[[ $h == "$(j "$REL" charter_hash)" ]] || { echo "the files in $DIR are not this release's Charter"; exit 1; }
echo "charter: $DIR is $h"
msg=$(j "$REL" statement)
[[ $msg == "fvllmp-charter-release|$h|$(j "$REL" charter_version)|$(j "$REL" previous)|$(j "$REL" effective_at)|per-relationship|$(j authority.json classical_sha256)" ]] \
    || { echo "the release's statement does not match its record or the authority"; exit 1; }
t=$(mktemp); trap 'rm -f "$t"' EXIT
j authority.json classical_pub > "$t"
[[ $(openssl pkey -pubin -in "$t" -outform DER | sha256sum | cut -d' ' -f1) == "$(j authority.json classical_sha256)" ]] \
    || { echo "authority.json's key does not match its fingerprint"; exit 1; }
printf '%s' "$msg" | openssl dgst -sha256 -verify "$t" -signature <(j "$REL" classical_signature | base64 -d) >/dev/null \
    && echo "authority (P-256): the signature verifies"
if [[ $(j "$REL" ml_dsa_65_signature) == null || -z $(j "$REL" ml_dsa_65_signature) ]]; then
    echo "ML-DSA-65: pending, so this release is not yet complete as a hybrid release"; exit 2
fi
# The ML-DSA-65 half: the whole hybrid item, with the shared signer's verifier
# (averato-pq-sign, built by native/build.sh, or AVERATO_PQ_SIGN).
SIGNER=${AVERATO_PQ_SIGN:-../apps/agents/priv/averato-pq-sign}
if [[ ! -x $SIGNER ]]; then
    echo "ML-DSA-65: present; to check it, build averato-pq-sign (native/build.sh) or set AVERATO_PQ_SIGN"; exit 2
fi
it=$(mktemp); trap 'rm -f "$t" "$it"' EXIT
python3 - "$REL" authority.json "$it" "$t" <<'PY'
import base64, json, subprocess, sys
rel, pub, out, pem = sys.argv[1:]
r = json.load(open(rel)); a = json.load(open(pub))
der = subprocess.run(["openssl", "pkey", "-pubin", "-in", pem, "-outform", "DER"], capture_output=True, check=True).stdout
json.dump({"statement": r["statement"], "signer": a["id"], "classical": "ecdsa-p256",
           "classical_pub": base64.b64encode(der[-65:]).decode(), "ml_dsa_pub": a["ml_dsa_65_pub"],
           "classical_sig": r["classical_signature"], "ml_dsa_sig": r["ml_dsa_65_signature"]}, open(out, "w"))
PY
"$SIGNER" verify "$it" fvllmp-charter-release >/dev/null \
    && echo "ML-DSA-65: verifies, with the P-256 half, for $(j authority.json id): the release is complete"
