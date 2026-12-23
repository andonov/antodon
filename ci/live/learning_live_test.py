#!/usr/bin/env python3
"""Does eagent learn for real? A live test against a running eagent and its
real model. Standard library only.

    EAGENT_URL=http://127.0.0.1:8080 EAGENT_TOKEN_FILE=~/.config/eagent/token \\
        python3 ci/live/learning_live_test.py [--only procedures|rules] [--keep]

The token file holds the operator token alone. The test makes its own
instances (lt-tank-<n>, lt-boiler-<n>) with synthetic metrics and deletes
them at the end (--keep leaves them for a look). It takes 5-15 minutes:
model answers, a 60 s outcome settle, and a learn cycle.

Part B: learned procedures
  B1  a live-data question goes to the model and teaches a procedure
  B2  a confirmed answer: the same question is answered without the model,
      in milliseconds, with the NEW readings (replayed, not a cached text)
  B3  the same question with other numbers reuses it (a slot)
  B4  an abnormal reading hands the question back to the model
  B5  an answer without the model marked wrong retires its procedure
  B6  without any feedback, the metrics settling in range make a second
      question's procedure trusted (the real outcome signal)
  B7  no learned answer on the instance repeats live readings as text
Part C: learned rules (does it get better, not just remember?)
  C1  held-out questions (never used for teaching) scored before
  C2  a site rule taught only through corrections on OTHER questions
  C3  a learn cycle turns the corrections into a rule for this instance
  C4  the held-out questions scored again with the same model: better,
      and nothing that passed before fails now
Exit status 0 when every check passed; the results also go to
--out (JSON).
"""
import argparse
import json
import re
import os
import random
import sys
import time
import urllib.error
import urllib.request

URL = os.environ.get("EAGENT_URL", "http://127.0.0.1:8080").rstrip("/")
RESULTS = []


def token():
    path = os.path.expanduser(os.environ.get("EAGENT_TOKEN_FILE", "~/.config/eagent/token"))
    with open(path) as f:
        return f.read().strip()


TOKEN = None


def call(method, path, body=None, timeout=600):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(URL + path, data=data, method=method,
                                 headers={"authorization": "Bearer " + TOKEN, "content-type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw)
        except ValueError:
            return e.code, {"error": raw.decode(errors="replace")}


def check(name, ok, detail=""):
    RESULTS.append({"check": name, "ok": bool(ok), "detail": detail})
    print(("PASS " if ok else "FAIL ") + name + (f"  ({detail})" if detail else ""), flush=True)
    return ok


def info(msg):
    print("     " + msg, flush=True)


def metrics(inst, values):
    s, r = call("POST", f"/api/v1/devices/{inst}/metrics", values)
    assert s in (200, 201, 202, 204), (s, r)


def chat(inst, msg, **kw):
    t0 = time.time()
    s, r = call("POST", f"/api/v1/instances/{inst}/chat", dict({"message": msg, "requester": "learning-test"}, **kw))
    r["_status"], r["_wall_ms"] = s, int((time.time() - t0) * 1000)
    info(f"asked {msg!r}: {s} path={r.get('path')} learned={r.get('learned')} "
         f"escalated={r.get('escalated')} {r.get('duration_ms')} ms; reply: {str(r.get('reply'))[:140]!r}")
    return r


def learned(r):
    """learned | merged | skipped | None: the API answers {"learned": "proc_..."} or {"skipped": "why"}."""
    v = r.get("learned")
    return next(iter(v)) if isinstance(v, dict) and v else v


def feedback(inst, run_id, helpful, correct=None):
    body = {"run_id": run_id, "helpful": helpful}
    if correct:
        body["correct_answer"] = correct
    return call("POST", f"/api/v1/instances/{inst}/feedback", body)


def procedures(inst):
    return call("GET", f"/api/v1/instances/{inst}/procedures")[1].get("procedures", [])


def put_instance(inst, profile):
    s, r = call("PUT", f"/api/v1/instances/{inst}", profile)
    assert s in (200, 201), (s, r)


def delete_instance(inst):
    call("DELETE", f"/api/v1/instances/{inst}")
    call("DELETE", f"/api/v1/knowledge/{inst}")


# -- Part B: procedures ----------------------------------------------------------------

def part_b(inst):
    put_instance(inst, {
        "name": "Learning test tank", "kind": "device",
        "description": "A water tank used by eagent's live learning test.",
        "metrics": [{"name": "level_pct", "unit": "%", "min": 20, "max": 90, "description": "fill level"},
                    {"name": "temp_c", "unit": "°C", "min": 5, "max": 40, "description": "water temperature"}],
        "monitor": {"enabled": False},
        "instructions": "Always read the current values with device_metrics before answering about them."})
    metrics(inst, {"level_pct": 55, "temp_c": 21})
    q = "What are the tank level and the water temperature right now?"

    # B1
    r = chat(inst, q)
    if not check("B1 a live-data question goes to the model", r.get("path") == "deep", r.get("path")):
        return
    steps = [p for p in procedures(inst) if p.get("kind") == "steps"]
    if not check("B1 it teaches a procedure from the model's tool calls",
                 learned(r) in ("learned", "merged") and steps,
                 f"learned={r.get('learned')}, procedures={[(p['kind'], p['status']) for p in procedures(inst)]}"):
        return
    proc = steps[0]["id"]

    # B2
    feedback(inst, r["run_id"], True)
    metrics(inst, {"level_pct": 61, "temp_c": 23})
    r2 = chat(inst, q)
    reply = str(r2.get("reply"))
    check("B2 a confirmed answer: the same question without the model", r2.get("path") == "fast", r2.get("path"))
    ms = r2.get("duration_ms")
    check("B2 in milliseconds", ms is not None and ms < 500, f"{ms} ms")
    # a routine listing gives each value now and its window, which may hold the
    # old 55 as its minimum; the learned sentence gives the values now only
    if reply.startswith("Routine check"):
        now_ok = re.search(r"level_pct: 61\b", reply) and re.search(r"temp_c: 23\b", reply)
    else:
        now_ok = "61" in reply and "23" in reply and "55" not in reply
    check("B2 with the new readings (61 %, 23 °C), not the old ones", bool(now_ok), reply[:200])

    # B3
    q_slot = "What were the tank level and the water temperature over the last 30 minutes?"
    r3a = chat(inst, q_slot)
    if r3a.get("path") == "deep" and r3a.get("run_id"):
        feedback(inst, r3a["run_id"], True)
        r3 = chat(inst, q_slot.replace("30", "45"))
        check("B3 the same question with another number reuses the procedure",
              r3.get("path") == "fast", f"path={r3.get('path')}")
    else:
        check("B3 the same question with another number reuses the procedure", False,
              f"first ask path={r3a.get('path')}")

    # B4
    metrics(inst, {"level_pct": 96, "temp_c": 23})
    r4 = chat(inst, q)
    check("B4 an abnormal reading (96 %) goes back to the model",
          r4.get("path") == "deep" and "abnormal" in str(r4.get("escalated")), f"path={r4.get('path')}, escalated={r4.get('escalated')}")

    # B5
    metrics(inst, {"level_pct": 60, "temp_c": 22})
    r5 = chat(inst, q)
    if r5.get("path") == "deep" and "now" in str(r5.get("escalated")):
        # the spike is over but still in the window: eagent asks the model about
        # it once (eagent #21), and answers on the fast path after that
        r5 = chat(inst, q)
    if r5.get("path") == "fast":
        # the procedure that gave this answer (B3 and B4 may have taught others)
        used = (r5.get("procedure") or {}).get("id") if isinstance(r5.get("procedure"), dict) else r5.get("procedure")
        used = used or proc
        feedback(inst, r5["run_id"], False)
        r5b = chat(inst, q)
        status = {p["id"]: p["status"] for p in procedures(inst)}.get(used)
        again = (r5b.get("procedure") or {}).get("id") if isinstance(r5b.get("procedure"), dict) else r5b.get("procedure")
        check("B5 an answer without the model marked wrong retires its procedure",
              status == "retired" and again != used, f"procedure {used}: status={status}, next answered by {again} ({r5b.get('path')})")
    else:
        check("B5 an answer without the model marked wrong retires its procedure", False,
              f"no fast answer to mark (path={r5.get('path')})")

    # B6: the outcome signal, no feedback
    q6 = "Is the water temperature within its normal range at the moment?"
    # a conversation of its own: in the earlier one the model may answer from
    # its last reply without reading (rightly not learned, B7)
    r6 = chat(inst, q6, conversation_id="b6")
    if r6.get("path") == "deep" and learned(r6) in ("learned", "merged"):
        info("waiting 75 s for the metrics to settle (in range) and score the run")
        for _ in range(8):
            metrics(inst, {"level_pct": 60, "temp_c": 22})
            time.sleep(10)
        r6b = chat(inst, q6, conversation_id="b6-again")
        check("B6 metrics settling in range make the procedure trusted, without feedback",
              r6b.get("path") == "fast", f"path={r6b.get('path')}")
    else:
        check("B6 metrics settling in range make the procedure trusted, without feedback", False,
              f"first ask path={r6.get('path')} learned={r6.get('learned')}")

    # B7
    bad = [p["id"] for p in procedures(inst) if p.get("kind") == "answer" and p.get("status") != "retired"
           and any(k in str(p.get("answer", "")).lower() for k in ("level_pct", "temp_c", " %", "°c"))]
    check("B7 no learned answer repeats live readings as text", not bad, f"{bad}")


# -- Part C: rules -----------------------------------------------------------------------

RULE = ("At this site every pressure is reported as absolute pressure: add 1.013 bar to the "
        "gauge reading of PT-7 and write the unit as bar(a).")


def golden_score(inst, case_ids):
    s, r = call("POST", f"/api/v1/instances/{inst}/golden/run", {})
    if s not in (200, 202):
        return None, f"golden run: {s} {r}"
    for _ in range(120):
        time.sleep(5)
        last = call("GET", f"/api/v1/instances/{inst}/golden")[1].get("last_run") or {}
        if last.get("status") == "done":
            cases = {c["id"]: c for c in last.get("cases", [])}
            passed = [cid for cid in case_ids if cases.get(cid, {}).get("passed")]
            return passed, last
    return None, "golden run did not finish in 10 minutes"


def part_c(inst):
    put_instance(inst, {
        "name": "Learning test boiler", "kind": "device",
        "description": "A small steam boiler used by eagent's live learning test.",
        "metrics": [{"name": "pt7_bar_g", "unit": "bar", "min": 0, "max": 10,
                     "description": "PT-7 drum pressure, gauge reading"}],
        "monitor": {"enabled": False}})
    s, r = call("POST", "/api/v1/knowledge/ingest", {
        "domain": inst, "source": "boiler.md", "format": "markdown",
        "text": "# Boiler\n\nPT-7 measures the steam drum pressure as a gauge reading (relative to the "
                "atmosphere). The safety valve opens at 10 bar on PT-7. Normal operation is 1 to 8 bar on PT-7.\n"})
    check("C0 the boiler's documentation is ingested", s == 200, f"{s}")
    metrics(inst, {"pt7_bar_g": 2.0})

    held_out = ["What is the boiler pressure now?",
                "Report the current steam drum pressure.",
                "How much pressure is in the boiler at the moment?",
                "Give me the drum pressure reading."]

    def add_held_out():
        ids = []
        for q in held_out:
            s, c = call("POST", f"/api/v1/instances/{inst}/golden",
                        {"question": q, "checks": [{"type": "contains", "text": "bar(a)"},
                                                    {"type": "contains", "text": "3.01"}]})
            ids.append((c.get("case") or {}).get("id"))
        return ids

    ids = add_held_out()
    if not check("C1 held-out cases created", all(ids), f"{ids}"):
        return
    before, last = golden_score(inst, ids)
    if before is None:
        check("C1 held-out questions scored before teaching", False, str(last))
        return
    check("C1 held-out questions scored before teaching", True, f"{len(before)} of {len(ids)} pass")
    before = [held_out[ids.index(i)] for i in before]
    # out of the golden set while rules are validated on it: truly held out
    for i in ids:
        call("DELETE", f"/api/v1/instances/{inst}/golden/{i}")

    # the rules before teaching: a learn cycle may start by itself while the
    # corrections come in (after 10 unanalysed runs), and count as well
    s0, before_status = call("GET", "/api/v1/learning")
    # C2: teaching on other wordings only
    teach = ["What does PT-7 read right now?", "Tell me the PT-7 value.", "Current pressure on PT-7, please.",
             "Is the drum pressure normal right now? Give the number.", "What pressure does the boiler run at currently?",
             "Pressure check on the boiler, now."]
    corrected = 0
    for q in teach:
        r = chat(inst, q, mode="deep")
        if r.get("run_id") and "bar(a)" not in str(r.get("reply")):
            value = "3.013 bar(a)"
            s, _ = feedback(inst, r["run_id"], False, f"PT-7 reads 2.0 bar gauge, which is {value}. {RULE}")
            corrected += s == 200
    check("C2 corrections given on teaching questions (never the held-out ones)", corrected >= 3,
          f"{corrected} corrected")

    # C3: first the corrected runs' outcomes settle (a run's metric verdict
    # comes about 60 s later and the correction must outlast it); a cycle run
    # before that sees no corrected run yet
    info("waiting 90 s for the corrected runs' outcomes to settle")
    time.sleep(90)
    info("running a learn cycle (several minutes)")
    s, cycle = call("POST", "/api/v1/learning", timeout=900)
    info(f"learn cycle: {s} {cycle}")
    # a cycle that started by itself may still be validating the rule (the one
    # asked for then returns at once): wait for it, up to 10 minutes
    deadline = time.time() + 600
    while True:
        s1, after_status = call("GET", "/api/v1/learning")
        gained = after_status.get("knowledge_active", 0) - before_status.get("knowledge_active", 0)
        if gained > 0 or time.time() > deadline:
            break
        time.sleep(15)
    check("C3 learn cycles turned the corrections into active rule(s)",
          s == 200 and gained > 0, f"promoted {cycle.get('candidates_promoted')}, active +{gained}")

    # C4: the same questions again
    ids = add_held_out()
    after, last = golden_score(inst, ids)
    if after is None:
        check("C4 held-out questions scored after teaching", False, str(last))
        return
    after = [held_out[ids.index(i)] for i in after]
    lost = [q for q in before if q not in after]
    check("C4 held-out questions improved", len(after) > len(before), f"{len(before)} -> {len(after)} of {len(ids)}")
    check("C4 nothing that passed before fails now", not lost, f"lost {lost}")


def main():
    global TOKEN
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", choices=["procedures", "rules"])
    ap.add_argument("--keep", action="store_true")
    ap.add_argument("--out", default="learning_live_test.json")
    args = ap.parse_args()
    TOKEN = token()
    n = random.randint(1000, 9999)
    tank, boiler = f"lt-tank-{n}", f"lt-boiler-{n}"
    t0 = time.time()
    try:
        if args.only in (None, "procedures"):
            print(f"== B: learned procedures ({tank})", flush=True)
            part_b(tank)
        if args.only in (None, "rules"):
            print(f"== C: learned rules ({boiler})", flush=True)
            part_c(boiler)
    finally:
        if not args.keep:
            for i in (tank, boiler):
                delete_instance(i)
    failed = [r for r in RESULTS if not r["ok"]]
    summary = {"url": URL, "minutes": round((time.time() - t0) / 60, 1),
               "passed": len(RESULTS) - len(failed), "failed": len(failed), "results": RESULTS}
    with open(args.out, "w") as f:
        json.dump(summary, f, indent=1)
    print(f"\n{summary['passed']} passed, {summary['failed']} failed in {summary['minutes']} min -> {args.out}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
