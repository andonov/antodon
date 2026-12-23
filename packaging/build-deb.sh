#!/bin/bash
# SPDX-FileCopyrightText: 2026 The Antodon authors
# SPDX-License-Identifier: Apache-2.0
#
# Inside the build image (packaging/build.sh runs it): the release with its
# own Erlang, the helper, and the .deb. /src the source (copied in), /work
# a scratch volume kept between builds (caches), /out the package.
set -euo pipefail
: "${VERSION:?}"
export HOME=/work/home CARGO_HOME=/work/cargo REBAR_CACHE_DIR=/work/home/.cache/rebar3 \
       GOPATH=/work/go GOMODCACHE=/work/go/mod GOCACHE=/work/go/cache GOFLAGS=-mod=readonly
mkdir -p "$HOME" "$CARGO_HOME" /out
ARCH=$(dpkg --print-architecture)

# a clean copy of the source: never the build output, the git store or credentials
rm -rf /work/src && mkdir -p /work/src
tar -C /src --exclude=./_build --exclude=./_run --exclude=./helper/target --exclude=./.git \
    --exclude='./config/*_token' --exclude='./erl_crash.dump' -cf - . | tar -C /work/src -xf -
cd /work/src

echo "== release (OTP $(erl -noshell -eval 'io:format("~s",[erlang:system_info(otp_release)]),halt().'), $(ldd --version | head -1))"
rebar3 as prod release -n antodon
REL=_build/prod/rel/antodon
echo "== helper"
(cd helper && cargo build --release --locked --quiet)

echo "== the Messenger's companion (eagent-peer, $(go version | cut -d' ' -f3))"
# static, reproducible: no cgo, no paths, no build id
(cd tools/peer && CGO_ENABLED=0 go build -trimpath -ldflags "-s -w -buildid=" -o /work/eagent-peer .)

echo "== package antodon_${VERSION}_${ARCH}"
STAGE=/work/stage
rm -rf "$STAGE" && mkdir -p "$STAGE/DEBIAN"
install -d "$STAGE/usr/lib/antodon" "$STAGE/usr/bin" "$STAGE/usr/lib/systemd/system" \
           "$STAGE/etc/antodon" "$STAGE/etc/apparmor.d" "$STAGE/usr/share/doc/antodon"
cp -a "$REL/." "$STAGE/usr/lib/antodon/"
install -m 0755 helper/target/release/antodon-helper "$STAGE/usr/lib/antodon/bin/antodon-helper"
install -m 0755 /work/eagent-peer "$STAGE/usr/lib/antodon/bin/eagent-peer"
ln -s ../lib/antodon/bin/antodon-cli "$STAGE/usr/bin/antodon"
install -m 0644 packaging/systemd/*.service "$STAGE/usr/lib/systemd/system/"
install -m 0644 packaging/apparmor/antodon packaging/apparmor/antodon-helper packaging/apparmor/antodon-peer "$STAGE/etc/apparmor.d/"
install -m 0640 packaging/antodon.conf "$STAGE/etc/antodon/antodon.conf"
install -m 0644 packaging/helper.toml "$STAGE/etc/antodon/helper.toml"
install -m 0644 packaging/proxies.list "$STAGE/etc/antodon/proxies.list"
install -m 0644 docs/functional-spec.md docs/notifications.md README.md "$STAGE/usr/share/doc/antodon/"
{
  echo "Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/"
  echo "Upstream-Name: Antodon"
  echo "Source: https://antodon.com/source"
  echo
  echo "Files: *"
  echo "Copyright: 2026 The Antodon authors"
  echo "License: Apache-2.0"
  echo " On Debian systems the full text is in /usr/share/common-licenses/Apache-2.0;"
  echo " NOTICE in /usr/share/doc/antodon/. Bundled components keep their own licences"
  echo " (REUSE.toml in the source; /usr/share/doc/antodon/LICENSES/)."
} > "$STAGE/usr/share/doc/antodon/copyright"
cp -a LICENSES "$STAGE/usr/share/doc/antodon/LICENSES"
# every third-party component and its licence; the build fails on one not allowed
python3 ci/check_dep_licences.py --out "$STAGE/usr/share/doc/antodon/third-party.txt" \
    --only-in "$STAGE/usr/lib/antodon/lib" > /dev/null
# the helper's Rust crates, each with its licence (the build fails on one without)
RSLIC="$STAGE/usr/share/doc/antodon/LICENSES/antodon-helper"
mkdir -p "$RSLIC"
(cd helper && cargo metadata --format-version 1 --locked) | python3 -c '
import json, sys
for p in json.load(sys.stdin)["packages"]:
    if p["source"] is not None:
        print(p["name"], p["version"], p["manifest_path"].rsplit("/", 1)[0])' |
while read -r CRATE VER DIR; do
  LICS=$(find "$DIR" -maxdepth 1 -type f \( -iname 'licen[cs]e*' -o -iname 'copying*' -o -iname 'unlicense*' \))
  [ -n "$LICS" ] || { echo "the helper's crate $CRATE has no licence file" >&2; exit 1; }
  for LIC in $LICS; do install -D -m 0644 "$LIC" "$RSLIC/${CRATE}@${VER}/$(basename "$LIC")"; done
done
# the companion's Go modules, each with its licence (the build fails on one without)
GOLIC="$STAGE/usr/share/doc/antodon/LICENSES/eagent-peer"
mkdir -p "$GOLIC"
(cd tools/peer && go list -deps -f '{{if .Module}}{{.Module.Path}} {{.Module.Version}} {{.Module.Dir}}{{end}}' . | sort -u) |
while read -r MOD VER DIR; do
  [ "$MOD" = "github.com/quanterall/eagent/tools/peer" ] && continue
  # a LICENSE file, or (REUSE, pion's) a LICENSES directory
  LICS=$(find "$DIR" -maxdepth 1 -type f \( -iname 'licen[cs]e*' -o -iname 'copying*' \); \
         if [ -d "$DIR/LICENSES" ]; then find "$DIR/LICENSES" -maxdepth 1 -type f; fi)
  [ -n "$LICS" ] || { echo "the companion's module $MOD has no licence file" >&2; exit 1; }
  for LIC in $LICS; do install -D -m 0644 "$LIC" "$GOLIC/${MOD//\//_}@${VER}/$(basename "$LIC")"; done
  echo "$MOD $VER" >> "$STAGE/usr/share/doc/antodon/third-party.txt"
done
install -m 0644 packaging/deb/conffiles "$STAGE/DEBIAN/conffiles"
install -m 0755 packaging/deb/postinst packaging/deb/prerm packaging/deb/postrm "$STAGE/DEBIAN/"

# library dependencies of every binary and NIF, as dpkg-shlibdeps sees them
mkdir -p /work/shl/debian && echo "Source: antodon" > /work/shl/debian/control
mapfile -t ELF < <(find "$STAGE/usr/lib/antodon" -type f \( -name '*.so' -o -perm -u+x \) -exec sh -c 'head -c4 "$1" | grep -q ELF && echo "$1"' _ {} \;)
SHLIBS=$(cd /work/shl && dpkg-shlibdeps -O --ignore-missing-info -e"${ELF[@]}" 2>/dev/null | sed -n 's/^shlibs:Depends=//p')
[ -n "$SHLIBS" ] || { echo "no shared library dependencies found" >&2; exit 1; }
sed -e "s/@VERSION@/$VERSION/" -e "s/@ARCH@/$ARCH/" -e "s/@SHLIBS@/$SHLIBS/" packaging/deb/control.in > "$STAGE/DEBIAN/control"
echo "Installed-Size: $(du -sk --exclude=DEBIAN "$STAGE" | cut -f1)" >> "$STAGE/DEBIAN/control"
(cd "$STAGE" && find . -path ./DEBIAN -prune -o -type f -print0 | sed -z 's|^\./||' | sort -z | xargs -0 md5sum > DEBIAN/md5sums)

fakeroot dpkg-deb --build --root-owner-group -Zxz "$STAGE" "/out/antodon_${VERSION}_${ARCH}.deb" >/dev/null
echo "== built /out/antodon_${VERSION}_${ARCH}.deb ($(du -h "/out/antodon_${VERSION}_${ARCH}.deb" | cut -f1))"
grep -E '^(Depends|Installed-Size):' "$STAGE/DEBIAN/control"
