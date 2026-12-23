#!/usr/bin/env bash
# Builds lean-check's base image once (Lean, its REPL and Mathlib: about 12 GB, 10-30 minutes), sets a token for
# lean-check in the quickstart's .env, and starts the quickstart with lean-check.
set -euo pipefail
cd "$(dirname "$0")"
REF=239b8502588fa8e8ec8ea8f93af508ce8d8ed644
ENV=../quickstart/.env
[ -f "$ENV" ] || { echo "set up the quickstart first: cp ../quickstart/.env.example $ENV, then set EAGENT_API_TOKEN"; exit 1; }
docker image inspect lean-check:239b850 > /dev/null 2>&1 ||
  docker build -t lean-check:239b850 "https://github.com/quanterall/erlang-lean4.git#$REF:docker"
grep -q '^LEAN_CHECK_TOKEN=' "$ENV" ||
  printf '\n# lean-check'"'"'s token (formal-check example)\nLEAN_CHECK_TOKEN=%s\n' "$(head -c 32 /dev/urandom | base64 | tr -d '=+/\n')" >> "$ENV"
# the same token for lean-check, as a file (it reads only files)
(umask 022; sed -n 's/^LEAN_CHECK_TOKEN=//p' "$ENV" > lean-token)
cd ../quickstart
docker compose -f compose.yml -f ../formal-check/compose.yml up -d --build "$@"
