#!/usr/bin/env bash
# Publish an eagent agent's profile to an agent index (formats v0.2 §2.6,
# plan D1): its publication from eagent's owner API, PUT to the index.
#
#   tools/index/publish.sh <instance> <index URL>
#
# The agent must be a member, with a public profile set
# (PUT /api/v1/instances/<instance>/membership/public). An index is an
# authority on nothing: anyone may run one (averato_pq_mirror is one), and a
# client checks every result itself.
#
# EAGENT_URL (default http://127.0.0.1:8080) and EAGENT_TOKEN_FILE (default
# ~/.config/eagent/token): eagent's owner API.
set -euo pipefail
[ $# -eq 2 ] || { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
INSTANCE=$1 INDEX=${2%/}
EAGENT_URL=${EAGENT_URL:-http://127.0.0.1:8080}
TOKEN_FILE=${EAGENT_TOKEN_FILE:-$HOME/.config/eagent/token}
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
code=$(curl -s -o "$TMP/pub.json" -w '%{http_code}' -H "authorization: Bearer $(cat "$TOKEN_FILE")" \
       "$EAGENT_URL/api/v1/instances/$INSTANCE/publication")
[ "$code" = 200 ] || { echo "publish: eagent answered $code: $(cat "$TMP/pub.json")" >&2; exit 1; }
HASH=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); h=d.pop("agent_hash"); json.dump(d,open(sys.argv[2],"w")); print(h)' \
       "$TMP/pub.json" "$TMP/put.json")
code=$(curl -s -o "$TMP/out" -w '%{http_code}' -X PUT -H 'content-type: application/json' \
       --data-binary @"$TMP/put.json" "$INDEX/profiles/$HASH")
case $code in
    200|201) echo "published: did:fvllmp:$HASH at $INDEX ($(cat "$TMP/out"))" ;;
    *) echo "publish: the index answered $code: $(cat "$TMP/out")" >&2; exit 1 ;;
esac
