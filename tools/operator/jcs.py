#!/usr/bin/env python3
"""JSON canonicalization (JCS, RFC 8785) of a JSON file, and its SHA-256: the
form the agent network's statements hash (eagent's eagent_jcs, the Averato
team's verifier). Keys in UTF-16 order, minimal escaping, integers only.
  jcs.py <file.json>          prints the canonical form
  jcs.py --sha256 <file.json> prints its SHA-256, lowercase hex
"""
import hashlib, json, sys


def enc(v):
    if v is None:
        return "null"
    if v is True:
        return "true"
    if v is False:
        return "false"
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        raise SystemExit("jcs: floats are refused (amounts are decimal strings)")
    if isinstance(v, str):
        out = []
        for ch in v:
            o = ord(ch)
            if ch == '"':
                out.append('\\"')
            elif ch == "\\":
                out.append("\\\\")
            elif ch in "\b\f\n\r\t":
                out.append({"\b": "\\b", "\f": "\\f", "\n": "\\n", "\r": "\\r", "\t": "\\t"}[ch])
            elif o < 0x20:
                out.append("\\u%04x" % o)
            else:
                out.append(ch)
        return '"' + "".join(out) + '"'
    if isinstance(v, list):
        return "[" + ",".join(enc(x) for x in v) + "]"
    if isinstance(v, dict):
        keys = sorted(v, key=lambda k: k.encode("utf-16-be"))
        return "{" + ",".join(enc(k) + ":" + enc(v[k]) for k in keys) + "}"
    raise SystemExit("jcs: unsupported value %r" % (v,))


if __name__ == "__main__":
    args = sys.argv[1:]
    sha = args[:1] == ["--sha256"]
    path = args[1] if sha else args[0]
    text = enc(json.load(open(path, encoding="utf-8"))).encode("utf-8")
    print(hashlib.sha256(text).hexdigest() if sha else text.decode("utf-8"))
