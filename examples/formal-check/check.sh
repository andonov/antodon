#!/usr/bin/env bash
# Check Lean files with lean-check directly, without a model: lean-check's verdicts as they are.
#   ./check.sh lean-files/interlock.lean [more.lean ...]
# lean-check is on an internal network only; the request goes through eagent's container, which shares it.
set -euo pipefail
cd "$(dirname "$0")"
QS=../quickstart
for f in "$@"; do
  echo "== $f"
  python3 -c 'import json,sys; print(json.dumps({"source": open(sys.argv[1]).read()}))' "$f" |
    (cd $QS && docker compose -f compose.yml -f ../formal-check/compose.yml exec -T eagent sh -c \
      'curl -s -m 300 -H "authorization: Bearer $LEAN_CHECK_TOKEN" -H "content-type: application/json" --data-binary @- http://lean-check:8530/check') |
    python3 -c '
import json, sys
v = json.load(sys.stdin)
print("status:", v["status"], "| reason:", v["reason"], "| %d ms" % v.get("elapsed_ms", 0))
for t in v.get("theorems", []): print("  theorem", t["name"], "axioms:", ", ".join(t["axioms"]) if isinstance(t["axioms"], list) else t["axioms"])
for e in v.get("errors", [])[:3]: print("  line %s: %s" % (e["line"], e["message"].strip().replace(chr(10), " ")[:160]))'
done
