#!/usr/bin/env bash
# An instance that tests things in eagent's sandbox before it answers (run_code). Needs the quickstart running.
set -euo pipefail
cd "$(dirname "$0")"
ENV=../quickstart/.env
TOKEN=$(sed -n 's/^EAGENT_API_TOKEN=//p' $ENV)
PORT=$(sed -n 's/^EAGENT_PORT=//p' $ENV)
API=${EAGENT_URL:-http://127.0.0.1:${PORT:-8080}}/api/v1/instances
H=(-H "authorization: Bearer $TOKEN" -H "content-type: application/json")
python3 -c '
import json
s = json.load(open("scenario.json"))
print(json.dumps({"name": "Tester (runs code to check)", "kind": "software", "tools": ["run_code", "calculate"],
                  "instructions": s["instructions"]}))' | curl -sf -X PUT "${H[@]}" "$API/tester" --data-binary @- > /dev/null
python3 -c 'import json; [print(json.dumps(q)) for q in json.load(open("scenario.json"))["questions"]]' | while IFS= read -r q; do
  echo "== $(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).splitlines()[0][:150])' "$q")"
  JOB=$(python3 -c 'import json,sys; print(json.dumps({"message": json.loads(sys.argv[1]), "mode": "deep", "max_tool_rounds": 8}))' "$q" |
        curl -sf -X POST "${H[@]}" "$API/tester/jobs" --data-binary @- | python3 -c 'import json,sys; print(json.load(sys.stdin)["job_id"])')
  while :; do R=$(curl -sf "${H[@]}" "$API/tester/jobs/$JOB"); echo "$R" | grep -q '"status":"running"' || break; sleep 3; done
  echo "$R" | python3 -c '
import json, sys
j = json.load(sys.stdin)
if j["status"] != "done": print("failed:", j.get("error")); sys.exit()
r = j["result"]
steps = [s for p in r["phase_trace"] if p["phase"] == "execute" for s in p["data"].get("steps", [])]
print(r["reply"].strip())
print("(run_code calls: %d, took %d s)" % (sum(1 for s in steps if s["tool"] == "run_code"), r["duration_ms"] // 1000))'
  echo
done
