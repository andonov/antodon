#!/usr/bin/env bash
# The cluster example: a shared cookie (once, never printed), then both nodes.
set -euo pipefail
cd "$(dirname "$0")"
[ -s cookie ] || (umask 077; head -c 32 /dev/urandom | base64 | tr -d '=+/\n' > cookie)
chmod 644 cookie        # read inside the containers by eagent's own user; keep this directory private
docker compose --env-file ../quickstart/.env -f ../quickstart/compose.yml -f compose.yml up -d --build "$@"
