#!/usr/bin/env bash
# lean-check's own proof search, without a model: a statement in, a proof (or a counterexample) out.
#   ./prove.sh "theorem t (n : ℕ) : Even (n * (n + 1))" [lemma ...]
set -euo pipefail
cd "$(dirname "$0")"
ST=$1; shift
python3 -c 'import json,sys; print(json.dumps({"statement": sys.argv[1], "lemmas": sys.argv[2:], "counterexample": True, "timeout": 180000}))' "$ST" "$@" |
  (cd ../quickstart && docker compose -f compose.yml -f ../formal-check/compose.yml exec -T eagent sh -c \
    'curl -s -m 300 -H "authorization: Bearer $LEAN_CHECK_TOKEN" -H "content-type: application/json" --data-binary @- http://lean-check:8530/prove') |
  python3 -c '
import json, sys
v = json.load(sys.stdin)
print("status:", v["status"], "| reason:", v["reason"], "| %d ms" % v.get("elapsed_ms", 0))
if v.get("proof"): print("proof:", v["proof"])
if v.get("counterexample"): print("counterexample:", v["counterexample"])
for t in v.get("theorems", []): print("statement:", t.get("statement"))
print("tried:", ", ".join("%s %s" % (t["tactic"], t["result"]) for t in v.get("tried", [])) or "-")'
