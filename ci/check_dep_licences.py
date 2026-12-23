#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The Antodon authors
# SPDX-License-Identifier: Apache-2.0
"""Every third-party dependency's licence allows shipping it in Antodon (Apache-2.0),
R0 W10.3, spec LIC-02: the Erlang packages (their hex metadata) and the helper's Rust crates
(cargo metadata). Unknown or not allowed: the check fails.

    ci/check_dep_licences.py [--out FILE [--only-in LIBDIR]]
        FILE: the list for the package's docs; LIBDIR: list only the Erlang packages in
        that release lib directory (all are checked either way)
"""
import json, pathlib, re, subprocess, sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
# allowed in a product under Apache-2.0: permissive, and weak copyleft that stays
# with its own files (MPL) or library (LGPL); no GPL or AGPL
ALLOWED = {"Apache-2.0", "MIT", "ISC", "BSD-2-Clause", "BSD-3-Clause", "Unlicense", "Unicode-3.0",
           "Unicode-DFS-2016", "Zlib", "CC0-1.0", "MPL-2.0", "LGPL-2.1-or-later", "LGPL-3.0-or-later"}
# what hex packages write instead of SPDX ids
ALIASES = {"Apache 2.0": "Apache-2.0", "Apache-2": "Apache-2.0", "Apache 2": "Apache-2.0",
           "BSD 2-Clause": "BSD-2-Clause", "BSD 3-Clause": "BSD-3-Clause", "MIT License": "MIT"}
# read from the licence text (an unspecific "BSD"), per version: a new version is read again
REVIEWED = {("getopt", "1.0.3"): "BSD-3-Clause",           # LICENSE: 3 clauses
            ("metrics", "1.0.1"): "BSD-3-Clause",          # LICENSE: 3 clauses (non-endorsement)
            ("jiffy", "1.1.2"): "MIT AND BSD-3-Clause"}    # LICENSE: MIT; double-conversion BSD-3


def allowed(expr):
    """An SPDX expression with AND, OR and parentheses: is it satisfiable with ALLOWED?"""
    tokens = re.findall(r"\(|\)|[A-Za-z0-9.+-]+", expr)
    pos = 0

    def atom():
        nonlocal pos
        t = tokens[pos]; pos += 1
        if t == "(":
            v = disj()
            pos += 1                                     # )
            return v
        return t in ALLOWED

    def conj():
        nonlocal pos
        v = atom()
        while pos < len(tokens) and tokens[pos] == "AND":
            pos += 1; v = atom() and v
        return v

    def disj():
        nonlocal pos
        v = conj()
        while pos < len(tokens) and tokens[pos] == "OR":
            pos += 1; v = conj() or v
        return v

    try:
        return disj() and pos == len(tokens)
    except IndexError:
        return False


def erlang_deps():
    for meta in sorted((ROOT / "_build/default/lib").glob("*/hex_metadata.config")):
        text = meta.read_text()
        name = re.search(r'<<"name">>,<<"([^"]+)">>', text).group(1)
        version = re.search(r'<<"version">>,<<"([^"]+)">>', text).group(1)
        lics = re.findall(r'<<"([^"]+)">>', (re.search(r'<<"licenses">>,\[([^\]]*)\]', text) or [None, ""])[1])
        if (name, version) in REVIEWED:
            expr = REVIEWED[(name, version)]
        else:
            ids = [ALIASES.get(l, l) for l in lics]
            expr = " AND ".join(ids) if ids else "NONE"     # several listed: all apply
        yield "erlang", name, version, expr


def rust_deps():
    out = subprocess.run(["cargo", "metadata", "--format-version", "1", "--locked"], cwd=ROOT / "helper",
                         check=True, capture_output=True, text=True).stdout
    for p in sorted(json.loads(out)["packages"], key=lambda p: p["name"]):
        if p["name"] != "antodon-helper":
            yield "rust", p["name"], p["version"], (p.get("license") or "NONE").replace("/", " OR ")


def main():
    rows = list(erlang_deps()) + list(rust_deps())
    if not any(k == "erlang" for k, *_ in rows):
        sys.exit("no Erlang dependencies found: run rebar3 compile first")
    bad = [r for r in rows if not allowed(r[3])]
    for kind, name, version, expr in rows:
        print(f"{'ok ' if allowed(expr) else 'BAD'}  {kind:6} {name:22} {version:12} {expr}")
    if "--out" in sys.argv:
        out = pathlib.Path(sys.argv[sys.argv.index("--out") + 1])
        listed = rows
        if "--only-in" in sys.argv:
            shipped = {p.name for p in pathlib.Path(sys.argv[sys.argv.index("--only-in") + 1]).iterdir()}
            listed = [r for r in rows if r[0] != "erlang" or f"{r[1]}-{r[2]}" in shipped]
        out.write_text("Third-party components in this package and their licences (SPDX).\n"
                       "Erlang/OTP: Apache-2.0. Licence texts: LICENSES/ and each component's source.\n\n" +
                       "".join(f"{k:6} {n:22} {v:12} {e}\n" for k, n, v, e in listed))
    if bad:
        sys.exit(f"{len(bad)} dependenc{'y' if len(bad) == 1 else 'ies'} without an allowed licence: "
                 + ", ".join(f"{n} {v} ({e})" for _, n, v, e in bad))
    print(f"dependency licences: {len(rows)} checked, all allowed")


if __name__ == "__main__":
    main()
