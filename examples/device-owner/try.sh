#!/usr/bin/env bash
# A device's owner: a pump's instance reads the pump's metrics, answers about them, and raises an alert on its own
# when one leaves its range. Needs the quickstart running (../quickstart: docker compose up -d) and its .env.
set -euo pipefail
cd "$(dirname "$0")"
ENV=../quickstart/.env
export EAGENT_API_TOKEN=$(sed -n 's/^EAGENT_API_TOKEN=//p' $ENV)
PORT=$(sed -n 's/^EAGENT_PORT=//p' $ENV)
export EAGENT_URL=${EAGENT_URL:-http://127.0.0.1:${PORT:-8080}}
H=(-H "authorization: Bearer $EAGENT_API_TOKEN" -H "content-type: application/json")
ask() {
  curl -sf -X POST "${H[@]}" "$EAGENT_URL/api/v1/instances/pump-02/chat" -d "{\"message\": \"$1\", \"mode\": \"deep\"}" |
    python3 -c 'import json,sys; r=json.load(sys.stdin); print("answer:", r["reply"]); print("(", r["duration_ms"], "ms; read the metrics:", r["quality"]["read_data"], ")")'
}

curl -sf -X DELETE "${H[@]}" "$EAGENT_URL/api/v1/instances/pump-02" > /dev/null || true   # a clean start
echo "== the pump's instance: its metrics with their normal ranges, checked every minute"
curl -sf -X PUT "${H[@]}" "$EAGENT_URL/api/v1/instances/pump-02" -d @profile.json |
  python3 -c 'import json,sys; p=json.load(sys.stdin)["profile"]; print("created:", p["id"], "metrics:", [m["name"] for m in p["metrics"]])'

echo "== the pump runs normally for a minute"
python3 pump_sim.py --seconds 60 --every 10 | tail -2
echo "== the operator asks"
ask "How is the pump running? Give the current pressure, flow and temperature."

echo "== the intake clogs (90 s); the monitor checks every minute, without the model"
python3 pump_sim.py --seconds 90 --every 10 --fault clog | tail -2
for i in $(seq 1 30); do
  A=$(curl -sf "${H[@]}" "$EAGENT_URL/api/v1/alerts" | python3 -c '
import json, sys
al = [a for a in json.load(sys.stdin)["alerts"] if a.get("instance") == "pump-02" and a.get("status") == "open"]
print(json.dumps(al) if al and any(a.get("analysis_status") == "done" for a in al) else "")')
  [ -n "$A" ] && break; sleep 10
done
echo "$A" | python3 -c '
import json, sys
t = sys.stdin.read().strip()
if not t:
    print("no alert with an analysis yet: the monitor checks every minute; see curl .../api/v1/alerts")
else:
    for a in json.loads(t):
        print("alert: %s = %s %s (normal %s..%s)" % (a["metric"], a["value"], a.get("unit", ""), a.get("min", "-"), a.get("max", "-")))
    for a in json.loads(t):
        if a.get("analysis_status") == "done":
            print("\nthe instance'"'"'s analysis (%s):\n%s" % (a["metric"], a["analysis"][:900]))
            break'
