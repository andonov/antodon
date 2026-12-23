#!/usr/bin/env python3
"""eagent's major functions, checked against a running eagent with a model.

    EAGENT_URL=http://127.0.0.1:8080 EAGENT_TOKEN_FILE=~/.config/eagent/token \\
        python3 ci/live/functional_live_test.py
    # in a cluster: EAGENT_SECOND_NODE=eagent@10.0.0.2 adds the checks across nodes

It makes temporary instances (lt-...) and removes them at the end, whatever
happens. Each check prints ok or FAIL with what it saw; the exit status is
the number of failures. Learning has its own test: learning_live_test.py.

The checks: access and tokens; an instance's life; metrics stored and read;
an answer from the instance's documents; an answer from live readings;
monitoring opening an alert for a reading out of range; the sandbox (code
runs, no network); a Lean proof; search by meaning and by a tag however
written; the public chat off unless enabled; the cluster (both nodes, a
request forwarded to the instance's node, owners asking across nodes); the
eagent prompt.
"""
import json
import os
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request

URL = os.environ.get("EAGENT_URL", "http://127.0.0.1:8080").rstrip("/")
SECOND = os.environ.get("EAGENT_SECOND_NODE", "")
TOKEN = open(os.path.expanduser(os.environ.get("EAGENT_TOKEN_FILE", "~/.config/eagent/token"))).read().strip()
FAILS = []


def call(method, path, body=None, token=True, timeout=300, headers=None):
    data = None if body is None else json.dumps(body).encode()
    h = {"content-type": "application/json"} if data else {}
    if token:
        h["authorization"] = "Bearer " + TOKEN
    h.update(headers or {})
    req = urllib.request.Request(URL + path, data, h, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw[:1] in (b"{", b"[") else raw.decode(errors="replace")), dict(r.headers)
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw), dict(e.headers)
        except ValueError:
            return e.code, raw.decode(errors="replace"), dict(e.headers)


def check(name, cond, seen=""):
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else "  (saw: %s)" % str(seen)[:300]))
    if not cond:
        FAILS.append(name)


def ask(inst, message):
    t0 = time.time()
    code, r, _ = call("POST", "/api/v1/instances/%s/chat" % inst, {"message": message, "mode": "deep"}, timeout=400)
    reply = r.get("reply", "") if isinstance(r, dict) else ""
    return code, reply, r, round(time.time() - t0)


PUMP = {
    "name": "Live-test pump (temporary)", "kind": "device", "owner": {"name": "live test"},
    "metrics": [{"name": "pressure_bar", "unit": "bar", "description": "discharge pressure", "min": 3.0, "max": 5.5}],
    "monitor": {"every_minutes": 1, "window_minutes": 2, "cooldown_minutes": 1},
    "instructions": "You are the owner of a test pump. Answer from your documentation and live readings, briefly.",
}


def main():
    print("eagent at %s%s" % (URL, ", second node " + SECOND if SECOND else ""))
    made = []
    try:
        # access
        check("health answers without a token", call("GET", "/api/health", token=False)[0] == 200)
        check("the API refuses a request without a token", call("GET", "/api/v1/instances", token=False)[0] == 401)
        code, who, _ = call("GET", "/api/v1/whoami")
        check("whoami says operator", code == 200 and who.get("role") == "operator", who)

        # an instance's life, on this node (a cluster would place it on the freest)
        code, c, _ = call("GET", "/api/v1/cluster")
        here = c.get("node") if isinstance(c, dict) and c.get("clustered") else None
        pin = "?node=" + here if here else ""
        code, r, _ = call("PUT", "/api/v1/instances/lt-pump" + pin, PUMP)
        made.append("lt-pump")
        check("an instance is created", code in (200, 201), r)
        code, r, _ = call("GET", "/api/v1/instances/lt-pump")
        check("and read back", code == 200 and "lt-pump" in json.dumps(r), r)
        code, r, _ = call("GET", "/api/v1/instances")
        check("and listed", "lt-pump" in [p.get("id") for p in r.get("profiles", [])], "")

        # metrics
        now = int(time.time() * 1000)
        for i, v in enumerate([4.1, 4.2, 4.3]):
            call("POST", "/api/devices/lt-pump/metrics", {"ts": now - (3 - i) * 1000, "metrics": {"pressure_bar": v}})
        code, r, _ = call("GET", "/api/devices/lt-pump/metrics?metric=pressure_bar&window_minutes=10")
        check("metrics are stored and read back", code == 200 and "4.3" in json.dumps(r), r)

        # documents
        code, r, _ = call("POST", "/api/knowledge/vector/ingest", {"domain": "lt-pump", "source": "manual.md",
            "text": "# Pump LT manual\n\n## Seals\n\nThe shaft seal of this pump is replaced every 4000 operating hours. "
                    "The seal kit's part number is SK-7731."})
        check("a document is added to the instance's knowledge", code == 200 and r.get("chunks", 0) >= 1, r)
        code, reply, r, s = ask("lt-pump", "What is the part number of the seal kit, and how often is the seal replaced?")
        check("an answer from its documentation (%ss)" % s, "SK-7731" in reply and "4000" in reply.replace(",", ""), reply or r)

        # live data
        code, reply, r, s = ask("lt-pump", "What is the discharge pressure now?")
        check("an answer from its live readings (%ss)" % s, "4.3" in reply, reply or r)

        # monitoring
        call("POST", "/api/devices/lt-pump/metrics", {"ts": int(time.time() * 1000), "metrics": {"pressure_bar": 7.9}})
        alert = None
        for _ in range(30):                                  # the monitor checks every minute
            code, r, _ = call("GET", "/api/v1/alerts?instance=lt-pump&status=open")
            alerts = r.get("alerts", []) if isinstance(r, dict) else []
            if alerts:
                alert = alerts[0]
                break
            time.sleep(10)
        check("a reading out of range opens an alert", alert is not None, "no alert in 5 minutes")

        # the sandbox
        code, r, _ = call("POST", "/api/v1/run_code", {"language": "python", "code": "print(6 * 7)"})
        check("the sandbox runs code", code == 200 and "42" in json.dumps(r), r)
        code, r, _ = call("POST", "/api/v1/run_code", {"language": "python", "code":
            "import socket\ntry:\n    socket.create_connection(('1.1.1.1', 80), 3); print('NET-OPEN')\nexcept OSError as e:\n    print('no network:', e)"})
        check("and it has no network", code == 200 and "NET-OPEN" not in json.dumps(r) and "no network" in json.dumps(r), r)

        # a Lean proof
        code, r, _ = call("POST", "/api/v1/prove", {"statement": "theorem t (n : ℕ) : Even (n * (n + 1))"}, timeout=400)
        check("Lean proves a statement", code == 200 and '"valid"' in json.dumps(r), r)

        # search
        code, r, _ = call("POST", "/api/knowledge/vector/ingest", {"domain": "lt-pump", "source": "tags.md",
            "text": "# Instruments\n\nPressure transmitter PT-101 sits on the discharge line."})
        code, r, _ = call("POST", "/api/knowledge/vector/search", {"domain": "lt-pump", "query": "pt_101", "k": 1})
        hits = r.get("results", []) if isinstance(r, dict) else []
        check("search finds a tag however it is written", hits and hits[0].get("id", "").startswith("tags.md"), r)
        code, r, _ = call("POST", "/api/knowledge/vector/search", {"domain": "lt-pump", "query": "how often must the gasket on the rotating axle be changed?", "k": 1})
        hits = r.get("results", []) if isinstance(r, dict) else []
        check("and by meaning, with no word in common", hits and hits[0].get("id", "").startswith("manual.md"), r)

        # the public chat
        check("the public chat is off unless the profile enables it", call("GET", "/api/public/lt-pump", token=False)[0] == 404)

        # the cluster
        if SECOND:
            code, r, _ = call("GET", "/api/v1/cluster")
            up = [n.get("node") for n in r.get("nodes", []) if n.get("status") == "up" or n.get("up") is True]
            check("both nodes are up", SECOND in up and len(up) >= 2, r)
            valve = {"name": "Live-test valve (temporary)", "kind": "component", "owner": {"name": "live test"},
                     "consults": ["lt-pump"],
                     "instructions": "You own a test valve. If asked about your state, answer exactly: "
                                     "LT-VALVE: open, flow normal."}
            code, r, _ = call("PUT", "/api/v1/instances/lt-valve?node=" + SECOND, valve)
            made.append("lt-valve")
            code, r, h = call("GET", "/api/v1/instances/lt-valve")
            check("a request for an instance on the other node is forwarded there",
                  code == 200 and h.get("x-eagent-node") == SECOND, h.get("x-eagent-node"))
            PUMP2 = dict(PUMP, depends_on=["lt-valve"], instructions=PUMP["instructions"] +
                         " When asked about the valve, ask its owner with ask_owner and quote its answer exactly.")
            call("PUT", "/api/v1/instances/lt-pump" + pin, PUMP2)
            code, reply, r, s = ask("lt-pump", "What is the state of the valve you depend on? Ask its owner.")
            check("an owner asks an owner on the other node (%ss)" % s,
                  "open" in reply.lower() and "could not ask" not in reply.lower(), reply or r)

            # an instance on the other node: its documents and alerts through this node
            code, r, _ = call("POST", "/api/knowledge/vector/ingest", {"domain": "lt-valve", "source": "valve.md",
                "text": "# Valve LT\n\nThe valve's actuator is serviced every 18 months; its spare actuator is AV-2290."})
            code, reply, r, s = ask("lt-valve", "What is your spare actuator's part number? Search your documentation.")
            check("an instance on the other node answers from documents added through this node (%ss)" % s,
                  "AV-2290" in reply, reply or r)
            valve_m = dict(valve, metrics=[{"name": "position_pct", "unit": "%", "min": 0, "max": 100}],
                           monitor={"every_minutes": 1, "window_minutes": 2, "cooldown_minutes": 1})
            call("PUT", "/api/v1/instances/lt-valve", valve_m)
            call("POST", "/api/devices/lt-valve/metrics", {"ts": int(time.time() * 1000), "metrics": {"position_pct": 130}})
            seen = None
            for _ in range(30):
                code, r, _ = call("GET", "/api/v1/alerts?instance=lt-valve&status=open")
                if isinstance(r, dict) and r.get("alerts"):
                    seen = r["alerts"][0]
                    break
                time.sleep(10)
            check("its alert is listed through this node", seen is not None, "no alert listed in 5 minutes")

        # the eagent prompt
        cli = shutil.which("eagent") or os.path.join(os.path.dirname(__file__), "..", "..", "tools", "cli", "eagent")
        env = dict(os.environ, EAGENT_URL=URL)
        out = subprocess.run([cli, "status"], capture_output=True, text=True, timeout=30, env=env)
        check("the prompt: eagent status", out.returncode == 0 and out.stdout.startswith("eagent:"), out.stdout + out.stderr)
        out = subprocess.run([cli, "ask", "lt-pump", "In one word: is your pressure reading above its normal range now?"],
                             capture_output=True, text=True, timeout=400, env=env)
        check("the prompt: eagent ask", out.returncode == 0 and out.stdout.strip() != "", out.stdout + out.stderr)
    finally:
        for dom in ("lt-pump", "lt-valve"):                 # the documents added above, domains and all
            call("DELETE", "/api/knowledge/vector/%s?all=true" % dom)
        for i in reversed(made):
            call("DELETE", "/api/v1/instances/" + i)
        left = [p.get("id") for p in call("GET", "/api/v1/instances")[1].get("profiles", []) if p.get("id", "").startswith("lt-")]
        check("the temporary instances are removed", not left, left)
        code, d, _ = call("GET", "/api/knowledge/vector/domains")
        leftd = [x for x in (d.get("domains", []) if isinstance(d, dict) else []) if x in ("lt-pump", "lt-valve")]
        check("and their documents", not leftd, leftd)
    print("functional: %s" % ("ok" if not FAILS else "%d FAILED: %s" % (len(FAILS), "; ".join(FAILS))))
    return len(FAILS)


if __name__ == "__main__":
    sys.exit(main())
