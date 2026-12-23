#!/usr/bin/env bash
# Check the learn app's Lean proofs with lean-check (github.com/quanterall/erlang-lean4).
# LEAN_CHECK_URL (e.g. http://10.0.0.2:8530) and LEAN_CHECK_TOKEN_FILE, as for eAgent's formal_check.
set -euo pipefail
: "${LEAN_CHECK_URL:?set LEAN_CHECK_URL}"
: "${LEAN_CHECK_TOKEN_FILE:?set LEAN_CHECK_TOKEN_FILE}"
cd "$(dirname "$0")"
for f in *.lean; do
  python3 - "$f" "$LEAN_CHECK_URL" "$LEAN_CHECK_TOKEN_FILE" <<'PY'
import json, re, sys, urllib.request
f, url, tokf = sys.argv[1:]
src = open(f).read()
ns = re.search(r"^namespace (\S+)", src, re.M).group(1)
names = [ns + "." + n for n in re.findall(r"^theorem (\S+)", src, re.M)]
body = {"source": src, "timeout": 120000, "theorems": names}
req = urllib.request.Request(url.rstrip("/") + "/check", data=json.dumps(body).encode(),
                             headers={"Authorization": "Bearer " + open(tokf).read().strip(),
                                      "Content-Type": "application/json"})
out = json.load(urllib.request.urlopen(req, timeout=200))
bad = [t["name"] for t in out.get("theorems", []) if t["status"] != "valid" or "sorryAx" in t.get("axioms", [])]
print(f"{f}: {out['status']}, {len(names) - len(bad)}/{len(names)} theorems valid, {out.get('elapsed_ms')} ms")
for t in out.get("theorems", []):
    print(f"  {t['status']:8} {t['name']}  axioms: {', '.join(t.get('axioms', []))}")
sys.exit(0 if out["status"] == "valid" and not bad else 1)
PY
done
