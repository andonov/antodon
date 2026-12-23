#!/usr/bin/env bash
# ci/browser/test.sh IMAGE — the admin pages' browser tests (admin.js) against
# a fresh eagent from IMAGE: a throwaway token and data, no model, no sandbox.
# The browser shares eagent's network namespace: no Docker network is made
# (a busy Docker host may have none to spare), and nothing is published on the host.
set -euo pipefail
IMAGE="${1:?usage: ci/browser/test.sh IMAGE}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TESTER="eagent-browser-test:$(sha256sum "$HERE/Dockerfile" "$HERE/admin.js" | sha256sum | cut -c1-12)"
NAME="eagent-browser-$$"
TOKEN="browser-$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
cleanup() { docker rm -f "$NAME" > /dev/null 2>&1 || true; }
trap cleanup EXIT

docker image inspect "$TESTER" > /dev/null 2>&1 || docker build -q -t "$TESTER" "$HERE" > /dev/null
docker run -d --name "$NAME" -e AGENTS_API_TOKEN="$TOKEN" -e SANDBOX_ENABLED=false -e MQTT_ENABLED=false \
    -e VLLM_BASE_URL=http://127.0.0.1:9/v1 -e EAGENT_ASSISTANT=true "$IMAGE" > /dev/null
in_node() { docker run --rm --network "container:$NAME" "$TESTER" "$@"; }
for i in $(seq 1 90); do
    in_node curl -sf -o /dev/null http://127.0.0.1:8080/api/health 2>/dev/null && break
    [[ "$(docker inspect -f '{{.State.Running}}' "$NAME")" == true ]] || { docker logs --tail 40 "$NAME"; exit 1; }
    [[ $i == 90 ]] && { echo "eagent did not start"; docker logs --tail 40 "$NAME"; exit 1; }
    sleep 2
done
# instances to list: three software components and a device
for p in 'browser-pump|{"name":"Browser pump","kind":"device","owner":{"name":"Plant team"}}' \
         'browser-api|{"name":"Orders API","kind":"software","owner":{"name":"Orders team"}}' \
         'browser-db|{"name":"Orders database","kind":"software","owner":{"name":"Orders team"}}'; do
    in_node curl -sf -o /dev/null -X PUT -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
        --data "${p#*|}" "http://127.0.0.1:8080/api/profiles/${p%%|*}"
done
docker run --rm --network "container:$NAME" -e BASE=http://127.0.0.1:8080 -e TOKEN="$TOKEN" "$TESTER"
