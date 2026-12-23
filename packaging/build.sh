#!/bin/bash
# SPDX-FileCopyrightText: 2026 The Antodon authors
# SPDX-License-Identifier: Apache-2.0
#
# Build antodon_<version>_<arch>.deb in the Ubuntu 22.04 build image (the
# glibc baseline), for the host's architecture (arm64 or amd64). Output:
# _build/pkg/. No bind mounts (so it also runs in a CI job that only has
# the Docker socket): the source goes in and the package comes out by
# docker cp; caches stay in the volume antodon-build-cache.
#   packaging/build.sh [VERSION]
# ANTODON_BUILD_IMAGE picks another build image (e.g. antodon-build:bookworm,
# packaging/build/Dockerfile.bookworm); ANTODON_BUILD_LIMITS holds docker run
# limits for a host that serves something else (e.g. "--cpus 0.5 --memory 900m
# --cpu-shares 2").
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE=${ANTODON_BUILD_IMAGE:-antodon-build:jammy}
# a package built from uncommitted changes says so
DIRTY=$([ -n "$(git -C "$ROOT" status --porcelain 2>/dev/null)" ] && echo .dirty || true)
# the UTC date and time come before the commit: two builds of one day are ordered
# by when they were made (by the hash, dpkg took 6b95a4b for older than 81f7bbd
# and kept the older package, 2026-12-20)
VERSION="${1:-0.1.0~r0.$(date -u +%Y%m%d.%H%M).$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo local)$DIRTY}"
mkdir -p "$ROOT/_build/pkg"
# the image is rebuilt when its Dockerfile changed (a cached image from an
# older Dockerfile built a package without the companion: no Go in it)
case "$IMAGE" in
  *:bookworm) DOCKERFILE="$ROOT/packaging/build/Dockerfile.bookworm" ;;
  *) DOCKERFILE="$ROOT/packaging/build/Dockerfile" ;;
esac
SUM=$(sha256sum "$DOCKERFILE" | cut -c1-16)
if [ "$(docker image inspect -f '{{index .Config.Labels "antodon.dockerfile"}}' "$IMAGE" 2>/dev/null)" != "$SUM" ]; then
  docker build --label "antodon.dockerfile=$SUM" -t "$IMAGE" -f "$DOCKERFILE" "$ROOT/packaging/build"
fi

CID=$(docker create ${ANTODON_BUILD_LIMITS:-} -e VERSION="$VERSION" -v antodon-build-cache:/work "$IMAGE" bash /src/packaging/build-deb.sh)
trap 'docker rm -f "$CID" >/dev/null 2>&1 || true' EXIT
# the source, never the build output, the git store or credentials
tar -C "$ROOT" --exclude=./_build --exclude=./_run --exclude=./helper/target --exclude=./.git \
    --exclude='./config/*_token' --exclude='./erl_crash.dump' --transform 's,^\.,src,' -cf - . \
    | docker cp - "$CID:/"
docker start -a "$CID"
docker cp "$CID:/out/." "$ROOT/_build/pkg/"
