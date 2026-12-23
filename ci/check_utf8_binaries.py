#!/usr/bin/env python3
"""ci/check_utf8_binaries.py — non-ASCII text in an Erlang binary literal
needs /utf8: <<"°C">> stores each character as one byte (° becomes 0xB0),
which is not UTF-8 and breaks JSON, regexes and comparisons."""
import glob, re, sys

PAT = re.compile(r'<<((?:"(?:[^"\\]|\\.)*"\s*)+?)(/utf8)?(\s*)(>>|,)')
bad = []
for f in sorted(glob.glob('apps/*/src/*.erl') + glob.glob('apps/*/test/*.erl')):
    src = open(f, encoding='utf-8').read()
    for m in PAT.finditer(src):
        line_start = src.rfind('\n', 0, m.start()) + 1
        if src[line_start:m.start()].lstrip().startswith('%'):
            continue
        if not m.group(2) and any(ord(c) > 127 for c in m.group(1)):
            bad.append(f"{f}:{src.count(chr(10), 0, m.start()) + 1}: {m.group(1).strip()[:60]}")
for b in bad:
    print(b)
sys.exit(1 if bad else 0)
