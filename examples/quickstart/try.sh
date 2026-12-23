#!/usr/bin/env bash
# One instance, one question. Needs the quickstart running (docker compose up -d) and .env with EAGENT_API_TOKEN.
set -euo pipefail
cd "$(dirname "$0")"
TOKEN=$(sed -n 's/^EAGENT_API_TOKEN=//p' .env)
PORT=$(sed -n "s/^EAGENT_PORT=//p" .env); API=${EAGENT_URL:-http://127.0.0.1:${PORT:-8080}}/api/v1/instances
H=(-H "authorization: Bearer $TOKEN" -H "content-type: application/json")

echo "== an instance: a pump's assistant, with the calculate tool"
curl -sf -X PUT "${H[@]}" "$API/pump-01" -d '{
  "name": "Pump 01",
  "kind": "device",
  "tools": ["calculate"],
  "instructions": "You assist the operators of a water pump. Answer briefly. Use calculate for every calculation."
}' | python3 -c 'import json,sys; p=json.load(sys.stdin)["profile"]; print("created:", p["id"], "tools:", p["tools"])'

echo "== a question"
curl -sf -X POST "${H[@]}" "$API/pump-01/chat" -d '{
  "message": "The pump moves 36 cubic metres per hour. How many litres per second is that?",
  "mode": "deep"
}' | python3 -c '
import json, sys
r = json.load(sys.stdin)
steps = [s for p in r["phase_trace"] if p["phase"] == "execute" for s in p["data"].get("steps", [])]
print("answer:", r["reply"])
print("tools used:", ", ".join("%s (%s)" % (s["tool"], "ok" if s["ok"] else "failed") for s in steps) or "none",
      "| path:", r["path"], "| took", r["duration_ms"], "ms")'
