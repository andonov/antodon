#!/usr/bin/env python3
"""Is STEM's cognitive pipeline working for real? A live check against a running eagent with its model.

    EAGENT_URL=http://127.0.0.1:8080 EAGENT_TOKEN_FILE=~/.config/eagent/token tools/checks/pipeline_live.py

A temporary device instance (two metrics with normal ranges), deleted at the end. What it checks, in order:
  1 learn      a model answer (deep path) teaches a procedure
  2 promote    it is trusted from the answer's own outcome (it read what it states), within seconds
  3 fast       the same question is answered by replaying it, without the model, in the model's own words
  4 peak       a spike that is over goes to the model once, saying the peak and the current value...
  5 peak again ...and from then on the fast answer reports the peak instead of asking the model again
  6 abnormal   a value out of range now: the replay hands over, and the model's answer says it is out of range
  7 all        a question about all the metrics, once trusted, hands over when any one of them is out of range
  8 tracker    STEM's tracker (GET /instances/<id>/pipeline): idle, every phase done, durations of one request
Exit status 0 when every stage passed. Takes a minute or two.
"""
import json
import os
import sys
import time
import urllib.error
import urllib.request

URL = os.environ.get("EAGENT_URL", "http://127.0.0.1:8080").rstrip("/") + "/api/v1"
TOKEN = open(os.path.expanduser(os.environ.get("EAGENT_TOKEN_FILE", "~/.config/eagent/token"))).read().strip()
ID = "pipeline-live-check"
ASK = "What is the outlet pressure now?"
RESULTS = []


def call(method, path, body=None, timeout=600):
    req = urllib.request.Request(URL + path, json.dumps(body).encode() if body is not None else None,
                                 {"authorization": "Bearer " + TOKEN, "content-type": "application/json"}, method=method)
    try:
        return json.load(urllib.request.urlopen(req, timeout=timeout))
    except urllib.error.HTTPError as e:
        return {"http_error": e.code, "body": e.read().decode(errors="replace")[:300]}


def metric(v):
    call("POST", "/devices/%s/metrics" % ID, {"pressure_bar": v})


def ask(conv, q=ASK):
    r = call("POST", "/instances/%s/chat" % ID, {"message": q, "conversation_id": conv})
    tr = r.get("phase_trace", [])
    r["_model"] = [p["data"].get("model") for p in tr if p["phase"] == "reason"]
    r["_match"] = next((p["data"] for p in tr if p["phase"] == "skill_match"), {})
    return r


def stage(name, ok, detail):
    RESULTS.append(ok)
    print("%-9s %s  %s" % (name, "PASS" if ok else "FAIL", detail))


def procedure(example=ASK):
    ps = [p for p in call("GET", "/instances/%s/procedures" % ID).get("procedures", []) if p.get("example") == example]
    return ps[0] if ps else {}


def main():
    call("DELETE", "/instances/" + ID)
    r = call("PUT", "/instances/" + ID, {
        "name": "Pipeline live check (temporary)", "kind": "device", "tools": ["device_metrics"],
        "owner": {"name": "Platform owner"},
        "metrics": [{"name": "pressure_bar", "unit": "bar", "min": 2, "max": 6, "description": "outlet pressure"},
                    {"name": "temp_c", "unit": "°C", "min": 0, "max": 80, "description": "motor temperature"}],
        "instructions": "For one current value, read it with device_metrics (operation summary, its metric, "
                        "window_minutes 10). For all metrics, use device_metrics operation list_metrics. Answer in one "
                        "sentence with the values and units, and say if one is outside its normal range."})
    if "http_error" in r:
        sys.exit("cannot create the instance: %s" % r)
    try:
        for v in (4.1, 4.3, 4.2):
            metric(v)
        call("POST", "/devices/%s/metrics" % ID, {"temp_c": 41})
        r = ask("c1")
        p = procedure()
        stage("1 learn", r.get("path") == "deep" and bool(p),
              "path %s, model %s, procedure %s (%s)" % (r.get("path"), r["_model"], p.get("id"), p.get("status")))
        t0 = time.time()
        while time.time() - t0 < 120 and procedure().get("status") == "progenitor":
            time.sleep(2)
        p = procedure()
        stage("2 promote", p.get("status") in ("committed", "mature"),
              "%s after %d s: %s" % (p.get("status"), time.time() - t0, p.get("reason")))
        metric(4.2)
        time.sleep(1)
        r = ask("c3")
        stage("3 fast", r.get("path") == "fast" and r["_model"] == [False] and
              not (r.get("reply") or "").startswith("Routine check"),
              "path %s, model %s, %d ms: %s" % (r.get("path"), r["_model"], r.get("duration_ms", 0),
                                                 (r.get("reply") or "")[:70].replace("\n", " ")))
        metric(7.5)
        time.sleep(0.2)
        metric(4.3)
        r = ask("c4")
        esc = r.get("escalated") or ""
        stage("4 peak", r.get("path") == "deep" and "now" in esc,
              "escalated %s: %s" % (esc, (r.get("reply") or "")[:80].replace("\n", " ")))
        r = ask("c4b")
        stage("5 peak again", r.get("path") == "fast" and "peaked at 7.5" in (r.get("reply") or "") and
              not (r.get("reply") or "").startswith("Routine check"),
              "path %s: %s" % (r.get("path"), (r.get("reply") or "")[:110].replace("\n", " ")))
        metric(7.9)
        r = ask("c5")
        reply = (r.get("reply") or "").lower()
        stage("6 abnormal", r.get("path") == "deep" and "7.9" in reply and ("range" in reply or "above" in reply or "high" in reply),
              "escalated %s: %s" % (r.get("escalated"), (r.get("reply") or "")[:90].replace("\n", " ")))
        metric(4.2)
        ALL = "List all the current metrics."
        r = ask("c7a", ALL)
        t0 = time.time()
        while time.time() - t0 < 60 and procedure(ALL).get("status") == "progenitor":
            time.sleep(2)
        steps = [x.get("args", {}).get("operation") for x in procedure(ALL).get("steps", [])]
        call("POST", "/devices/%s/metrics" % ID, {"temp_c": 93})
        r = ask("c7b", ALL)
        stage("7 all", "list_metrics" in steps and r.get("path") == "deep" and "temp_c" in (r.get("escalated") or ""),
              "procedure steps %s (%s), escalated %s" % (steps, procedure(ALL).get("status"), r.get("escalated")))
        call("POST", "/devices/%s/metrics" % ID, {"temp_c": 41})
        st = call("GET", "/instances/%s/pipeline" % ID)
        s = st.get("status") or {}
        phases = s.get("phases") or {}
        stage("8 tracker", s.get("pipeline_state") == "idle" and len(phases) == 8 and
              all(x.get("state") == "done" for x in phases.values()) and (s.get("last_task_duration_ms") or 1e9) < 120000,
              "state %s, %d phases done, last request %s ms, %s requests" % (
                  s.get("pipeline_state"), sum(1 for x in phases.values() if x.get("state") == "done"),
                  s.get("last_task_duration_ms"), s.get("total_tasks")))
    finally:
        call("DELETE", "/instances/" + ID)
    print("%d of %d stages passed" % (sum(RESULTS), len(RESULTS)))
    sys.exit(0 if all(RESULTS) else 1)


if __name__ == "__main__":
    main()
