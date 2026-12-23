#!/bin/bash
# SPDX-FileCopyrightText: 2026 The Antodon authors
# SPDX-License-Identifier: Apache-2.0
#
# Antodon's protection simulation on eSE (apps/psim): a heterogeneous system
# under attack, each component owned by an agent running Antodon's detection
# and response. Development only: it runs here, in one Erlang node.
#   tools/sim.sh run [profile=smb|enterprise] [scale=N] [kill_switch=true] [json=FILE]
#   tools/sim.sh sweep [profile=...] [scales=1,2,4,8] [json=FILE]
#   tools/sim.sh run full_owners=critical|all|N [speed=1.0] [duration_s=600]   phase 2
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
rebar3 compile >/dev/null
# eagent's data, for full owners (phase 2): a directory of its own, removed after
PSIM_DATA_DIR="$(mktemp -d -t psim-eagent.XXXXXX)"
export PSIM_DATA_DIR
trap 'rm -rf "$PSIM_DATA_DIR"' EXIT
erl -noshell +P 4000000 -pa _build/default/lib/*/ebin \
    -eval 'psim_cli:main(init:get_plain_arguments()), halt().' -extra "$@"
