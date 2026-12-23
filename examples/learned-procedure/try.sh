#!/usr/bin/env bash
# A learned procedure: a tank's instance answers a routine question with the model once; after a person confirms the
# answer, the same question is answered from the learned procedure, without the model, in milliseconds, with the
# readings of the moment. A reading outside its normal range sends the question back to the model.
# Needs the quickstart running (../quickstart: docker compose up -d) and its .env, or EAGENT_URL and EAGENT_API_TOKEN.
set -euo pipefail
cd "$(dirname "$0")"
ENV=../quickstart/.env
if [ -z "${EAGENT_API_TOKEN:-}" ]; then
  export EAGENT_API_TOKEN=$(sed -n 's/^EAGENT_API_TOKEN=//p' $ENV)
  PORT=$(sed -n 's/^EAGENT_PORT=//p' $ENV)
fi
export EAGENT_URL=${EAGENT_URL:-http://127.0.0.1:${PORT:-8080}}
ID=${TANK_ID:-tank-01}
H=(-H "authorization: Bearer $EAGENT_API_TOKEN" -H "content-type: application/json")
Q="What are the tank level and the water temperature right now?"

readings() {
  curl -sf -X POST "${H[@]}" "$EAGENT_URL/api/devices/$ID/metrics" -d "{\"metrics\": {\"level_pct\": $1, \"temp_c\": $2}}" > /dev/null
  echo "   readings now: level $1 %, temperature $2 °C"
}
# ask: the reply, the path (deep: the model; fast: a learned procedure), the time; saves the run id
ask() {
  curl -sf -X POST "${H[@]}" "$EAGENT_URL/api/v1/instances/$ID/chat" -d "{\"message\": \"$Q\"}" > .last.json
  python3 - <<'PY'
import json
r = json.load(open(".last.json"))
path = {"deep": "the model", "fast": "a learned procedure, no model"}.get(r.get("path"), r.get("path"))
print("   answered by: %s, in %s ms" % (path, r.get("duration_ms")))
if r.get("escalated"):
    e = str(r["escalated"])
    print("   sent back to the model:", "a reading outside its normal range" if "abnormal" in e else e)
if isinstance(r.get("learned"), dict) and r["learned"].get("learned"):
    print("   learned a procedure from it:", r["learned"]["learned"])
print("   answer:", str(r.get("reply")).strip().replace("\n", "\n           ")[:600])
PY
}

curl -sf -X DELETE "${H[@]}" "$EAGENT_URL/api/v1/instances/$ID" > /dev/null || true   # a clean start
curl -sf -X PUT "${H[@]}" "$EAGENT_URL/api/v1/instances/$ID" -d @profile.json \
  | python3 -c 'import json,sys; p=json.load(sys.stdin)["profile"]; print("== the tank'"'"'s instance:", p["id"], [m["name"] for m in p["metrics"]])'

echo "== 1. a routine question, the first time: the model reads the metrics and answers"
readings 55 21
ask

echo "== 2. the operator confirms the answer: the procedure is trusted"
RUN=$(python3 -c 'import json; print(json.load(open(".last.json"))["run_id"])')
curl -sf -X POST "${H[@]}" "$EAGENT_URL/api/v1/instances/$ID/feedback" -d "{\"run_id\": \"$RUN\", \"helpful\": true}" > /dev/null
curl -sf "${H[@]}" "$EAGENT_URL/api/v1/instances/$ID/procedures" \
  | python3 -c 'import json,sys; [print("   procedure %s: %s, steps: %s" % (p["id"], p["status"], [s.get("tool") for s in p.get("steps", [])])) for p in json.load(sys.stdin)["procedures"]]'

echo "== 3. the same question with new readings: answered without the model"
readings 61 23
ask

echo "== 4. a reading outside its normal range (level 96 %, normal 20..90): back to the model"
readings 96 23
ask

rm -f .last.json
echo "== done. Remove the instance: curl -X DELETE -H \"authorization: Bearer \$EAGENT_API_TOKEN\" $EAGENT_URL/api/v1/instances/$ID"
