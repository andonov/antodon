#!/usr/bin/env bash
# The companion binary the end-to-end test runs (apps/web/test/market_full_e2e_test.erl):
# tools/peer/testdata/eagent-peer-bin, built in the Go image (no Go on the host needed).
#   tools/peer/testdata/build-test-bin.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
docker run --rm -v "$HERE":/src -v "${GOMOD_VOLUME:-fvllmp-gomod}":/go/pkg/mod -w /src golang:1.24-alpine \
    sh -c 'CGO_ENABLED=0 go build -o /src/testdata/eagent-peer-bin .'
[ -w "$HERE/testdata/eagent-peer-bin" ] || sudo chown "$(id -u):$(id -g)" "$HERE/testdata/eagent-peer-bin"
echo "built: tools/peer/testdata/eagent-peer-bin"
