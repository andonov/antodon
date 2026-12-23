#!/usr/bin/env python3
"""eagent's work spread over two nodes, seen through its own API (README.md).

    ./try.py               placement, six questions at once, where the work ran
    ./try.py --failover    then node b stopped and started again: what clients see meanwhile
    ./try.py --keep        keep the six instances afterwards

Everything goes through node a: any node accepts any request. Needs ./up.sh first.
Settings: EAGENT_A_URL, EAGENT_B_URL (default: the ports in ../quickstart/.env), the token from that .env.
"""
import json
import os
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ENV = {}
for line in open(os.path.join(HERE, "../quickstart/.env")):
    if "=" in line and not line.startswith("#"):
        k, v = line.strip().split("=", 1)
        ENV[k] = v
TOKEN = ENV["EAGENT_API_TOKEN"]
A = os.environ.get("EAGENT_A_URL", "http://127.0.0.1:%s" % ENV.get("EAGENT_PORT", "8080"))
B = os.environ.get("EAGENT_B_URL", "http://127.0.0.1:%s" % ENV.get("EAGENT_B_PORT", "8081"))
N = 6


def call(method, url, body=None, timeout=60):
    """(status, headers, json) of one request."""
    req = urllib.request.Request(url, json.dumps(body).encode() if body is not None else None,
                                 {"authorization": "Bearer " + TOKEN, "content-type": "application/json"},
                                 method=method)
    try:
        r = urllib.request.urlopen(req, timeout=timeout)
        return r.status, r.headers, json.load(r)
    except urllib.error.HTTPError as e:
        try:
            return e.code, e.headers, json.load(e)
        except ValueError:
            return e.code, e.headers, {}
    except (urllib.error.URLError, OSError):
        return 0, {}, {}                       # not reachable (a stopped node)


def short(node):
    return node.split("@")[1] if "@" in node else node


def cluster():
    st, _, c = call("GET", A + "/api/v1/cluster")
    if st != 200 or not c.get("clustered"):
        sys.exit("node a is not in a cluster (./up.sh first): %s" % c)
    return c


def show_nodes(c):
    print("  %-12s %-5s %9s %12s %6s %7s" % ("node", "state", "instances", "model calls", "jobs", "score"))
    for n in c["nodes"]:
        print("  %-12s %-5s %9s %12s %6s %7.2f" % (short(n["node"]), "up" if n["up"] else "DOWN", n["instances_count"],
                                                 "%d/%d" % (n["model_inflight"], n["model_slots"]),
                                                 "%d/%d" % (n["jobs_running"], n["job_slots"]), n["score"]))


def counters(c):
    return {n["node"]: (n.get("model_calls", 0), n.get("model_calls_for_peers", 0), n.get("model_calls_sent", 0))
            for n in c["nodes"]}


def main():
    here = cluster()
    me = here["node"]
    print("== 1. The nodes, as node a sees them")
    show_nodes(here)
    print("  (lower score = more room: jobs, model calls and CPU in use, little memory, many instances)\n")

    print("== 2. Six new instances, all created through node a; eagent places each where there's more room")
    ids = ["dist-%d" % i for i in range(1, N + 1)]
    home = {}
    for i in ids:
        nxt = cluster()["next_instance_on"]
        st, h, _ = call("PUT", A + "/api/v1/instances/" + i,
                        {"name": "Calculator " + i, "kind": "software", "tools": ["calculate"],
                         "instructions": "Use calculate for the arithmetic, then explain the steps in two sentences."})
        home[i] = h.get("x-eagent-node") or me
        print("  %-7s -> %-10s (HTTP %d; node a expected %s)" % (i, short(home[i]), st, short(nxt)))
    print()

    before = counters(cluster())
    print("== 3. One question to each, all at once, through node a")
    out, t0 = {}, time.time()

    def ask(i, k):
        st, h, j = call("POST", A + "/api/v1/instances/%s/jobs" % i,
                        {"message": "What is %d * 37 + %d?" % (k * 11, k), "mode": "deep"})
        if st != 202:
            out[i] = ("refused: HTTP %d %s" % (st, j.get("error")), h.get("x-eagent-node") or me, 0)
            return
        while True:
            st, h, s = call("GET", A + "/api/v1/instances/%s/jobs/%s" % (i, j["job_id"]))
            if st != 200 or s.get("status") != "running":
                break
            time.sleep(1.5)
        reply = (s.get("result") or {}).get("reply") or s.get("error") or "HTTP %d" % st
        out[i] = (" ".join(reply.split())[:70], h.get("x-eagent-node") or me, time.time() - t0)

    ts = [threading.Thread(target=ask, args=(i, k)) for k, i in enumerate(ids, 1)]
    [t.start() for t in ts]
    [t.join() for t in ts]
    for i in ids:
        r, node, secs = out[i]
        print("  %-7s answered by %-10s after %3.0f s: %s" % (i, short(node), secs, r))
    after = cluster()
    print()

    print("== 4. Where the model calls ran during step 3")
    print("  %-12s %16s %22s %20s" % ("node", "model calls run", "of them for the other", "sent to the other"))
    for n in after["nodes"]:
        b = before.get(n["node"], (0, 0, 0))
        a = counters(after)[n["node"]]
        print("  %-12s %16d %22d %20d" % (short(n["node"]), a[0] - b[0], a[1] - b[1], a[2] - b[2]))
    print("  (a node sends a call away when its model slots are clearly busier than the other's)\n")

    if "--failover" in sys.argv:
        failover(ids, home, me)
    if "--keep" not in sys.argv:
        for i in ids:
            call("DELETE", A + "/api/v1/instances/" + i)
        print("(the six instances are deleted; --keep keeps them)")


def failover(ids, home, me):
    on_b = [i for i in ids if home[i] != me]
    on_a = [i for i in ids if home[i] == me]
    cid = subprocess.run(["docker", "ps", "-q", "--filter", "label=com.docker.compose.project=eagent-quickstart",
                          "--filter", "label=com.docker.compose.service=eagent-b"],
                         capture_output=True, text=True).stdout.strip()
    if not cid or not on_b:
        print("== 5. (failover skipped: node b's container not found, or no instance on b)")
        return
    print("== 5. Node b stopped")
    subprocess.run(["docker", "stop", cid], capture_output=True)
    time.sleep(3)
    for i in [on_a[0]] if on_a else []:
        st, _, j = call("POST", A + "/api/v1/instances/%s/chat" % i, {"message": "What is 2 + 2?"}, timeout=300)
        print("  %s (on a) -> HTTP %d: %s" % (i, st, " ".join((j.get("reply") or "").split())[:50]))
    st, h, j = call("GET", A + "/api/v1/instances/" + on_b[0])
    print("  %s (on b) -> HTTP %d: %s (retry after %s s)" % (on_b[0], st, j.get("error"), h.get("retry-after")))
    print("  a new instance now goes to:", short(cluster()["next_instance_on"]))
    print("== 6. Node b started again")
    subprocess.run(["docker", "start", cid], capture_output=True)
    for _ in range(60):
        st, _, _ = call("GET", B + "/api/health", timeout=3)
        if st == 200:
            break
        time.sleep(3)
    for _ in range(10):
        st, _, _ = call("GET", A + "/api/v1/instances/" + on_b[0])
        if st == 200:
            break
        time.sleep(2)
    print("  %s (on b) -> HTTP %d" % (on_b[0], st))
    show_nodes(cluster())
    print()


if __name__ == "__main__":
    if call("GET", A + "/api/health", timeout=5)[0] != 200:
        sys.exit("cannot reach node a at %s: ./up.sh first" % A)
    main()
