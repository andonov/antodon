#!/usr/bin/env python3
"""The FVLLMP Charter's identity (docs/CHARTER-PLAN.md, section 3), exactly as
FVLLMP computes it (maintenance/federation.sh charter_hash):

  SHA-256( b"dgx-federation-charter\n"
           || SHA-256(CHARTER.md, its bytes as they are)
           || SHA-256(charter.json canonical: sorted keys, separators "," and ":",
                      no whitespace, UTF-8, non-ASCII not escaped) )

as lowercase hex. Usage: charter_hash.py <directory with both files>
"""
import hashlib, json, sys

d = sys.argv[1] if len(sys.argv) > 1 else "."
md = open(d + "/CHARTER.md", "rb").read()
js = json.dumps(json.load(open(d + "/charter.json", encoding="utf-8")),
                sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
print(hashlib.sha256(b"dgx-federation-charter\n" + hashlib.sha256(md).digest()
                     + hashlib.sha256(js).digest()).hexdigest())
