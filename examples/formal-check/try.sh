#!/usr/bin/env bash
# An instance that proves its claims with Lean before it states them. Needs ./up.sh done.
#   ./try.sh [scenario]     scenarios: bounds (default), units, interlock, algorithm, refute
set -euo pipefail
cd "$(dirname "$0")"
SC=scenarios/${1:-bounds}.json
[ -f "$SC" ] || { echo "no scenario $SC; there are: $(ls scenarios | sed 's/.json//' | tr '\n' ' ')"; exit 1; }
ENV=../quickstart/.env
TOKEN=$(sed -n 's/^EAGENT_API_TOKEN=//p' $ENV)
PORT=$(sed -n 's/^EAGENT_PORT=//p' $ENV)
API=${EAGENT_URL:-http://127.0.0.1:${PORT:-8080}}/api/v1/instances
H=(-H "authorization: Bearer $TOKEN" -H "content-type: application/json")
ask() {
  echo "== $1"
  # a job, polled: proving can take minutes (a check, Lean's errors, a revision, again)
  JOB=$(python3 -c 'import json,sys; print(json.dumps({"message": sys.argv[1], "mode": "deep", "max_tool_rounds": 12}))' "$1" |
        curl -sf -X POST "${H[@]}" "$API/engineer/jobs" --data-binary @- | python3 -c 'import json,sys; print(json.load(sys.stdin)["job_id"])')
  while :; do
    R=$(curl -sf "${H[@]}" "$API/engineer/jobs/$JOB")
    echo "$R" | grep -q '"status":"running"' || break
    sleep 5
  done
  echo "$R" | python3 -c '
import json, sys
j = json.load(sys.stdin)
if j["status"] != "done":
    print("failed:", j.get("error")); sys.exit()
r = j["result"]
steps = [s for p in r["phase_trace"] if p["phase"] == "execute" for s in p["data"].get("steps", [])]
print(r["reply"].strip())
print("(formal_check calls: %d, took %d s)" % (sum(1 for s in steps if s["tool"] == "formal_check"), r["duration_ms"] // 1000))'
  echo
}
echo "scenario: $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["about"])' "$SC")"
python3 -c '
import json, sys
s = json.load(open(sys.argv[1]))
print(json.dumps({"name": "Engineer (proves its claims)", "kind": "software", "tools": ["formal_check", "calculate"],
                  "instructions": s["instructions"]}))' "$SC" |
  curl -sf -X PUT "${H[@]}" "$API/engineer" --data-binary @- > /dev/null
while IFS= read -r q; do ask "$q"; done < <(python3 -c 'import json,sys; [print(json.dumps(q)) for q in json.load(open(sys.argv[1]))["questions"]]' "$SC" | python3 -c 'import json,sys; [print(json.loads(l).replace(chr(10), " ")) for l in sys.stdin]')
