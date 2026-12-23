#!/usr/bin/env python3
"""eagent webhook receiver: eagent's events (alerts, owner requests,
procedures, golden runs) pushed to your service instead of polled.

Standard library only. Run it next to your service (e.g. the
component-owner-agent), on a URL eagent may call:

    EAGENT_WEBHOOK_SECRET=<secret from the webhook's creation> \\
        python3 eagent_webhook_receiver.py --port 8099

Register the webhook once with your client token (the secret is shown only
in that answer):

    curl -s -X POST "$EAGENT_URL/api/v1/webhooks" \\
      -H "Authorization: Bearer $EAGENT_TOKEN" -H 'content-type: application/json' \\
      -d '{"url": "http://coa-agent:8099/eagent", "events": ["alert.opened", "alert.analysed",
           "alert.resolved", "approval.requested", "approval.decided", "golden.finished"]}'

What it does with each delivery:
  1. checks the signature: x-eagent-signature = "v1=" + hex HMAC-SHA256(secret,
     "<x-eagent-timestamp>.<body>"), and that the timestamp is recent;
  2. ignores a delivery it has seen (eagent tries again when an answer is
     not a 2xx within 5 s, so a slow answer can mean a second delivery);
  3. answers 204 at once and handles the event in a worker thread, so eagent
     never waits on your processing.
Replace handle() with what your service does.
"""
import argparse
import collections
import hashlib
import hmac
import json
import os
import queue
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MAX_SKEW_S = 300            # a delivery older (or newer) than this is refused
SEEN = collections.OrderedDict()
SEEN_MAX = 5000
SEEN_LOCK = threading.Lock()
WORK = queue.Queue()


def handle(event):
    """Your service's reaction to one event (runs in the worker thread)."""
    t, inst, data = event["type"], event["instance"], event.get("data", {})
    if t == "alert.opened":
        what = f'{data.get("metric")} = {data.get("value")}' if data.get("metric") else data.get("detail", "")
        print(f"ALERT on {inst}: {what}", flush=True)
    elif t == "alert.analysed":
        print(f"analysis for {inst}: {(data.get('analysis') or '')[:300]}", flush=True)
    elif t == "approval.requested":
        print(f"{inst} waits for its owner: {data.get('summary')} (request {data.get('id')})", flush=True)
    elif t == "golden.finished":
        print(f"golden run on {inst}: {data.get('passed')}/{data.get('total')} pass; "
              f"regressions {data.get('regressions')}", flush=True)
    else:
        print(f"{t} on {inst}", flush=True)


def valid(secret, headers, body):
    ts = headers.get("x-eagent-timestamp", "")
    sig = headers.get("x-eagent-signature", "")
    if not ts.isdigit() or abs(time.time() - int(ts) / 1000) > MAX_SKEW_S:
        return False
    mac = hmac.new(secret.encode(), ts.encode() + b"." + body, hashlib.sha256).hexdigest()
    return hmac.compare_digest(sig, "v1=" + mac)


def first_time(delivery_id):
    with SEEN_LOCK:
        if delivery_id in SEEN:
            return False
        SEEN[delivery_id] = True
        while len(SEEN) > SEEN_MAX:
            SEEN.popitem(last=False)
        return True


class Receiver(BaseHTTPRequestHandler):
    secret = ""
    path_expected = "/eagent"

    def do_POST(self):
        if self.path != self.path_expected:
            return self.reply(404)
        body = self.rfile.read(int(self.headers.get("content-length", "0") or 0))
        headers = {k.lower(): v for k, v in self.headers.items()}
        if not valid(self.secret, headers, body):
            return self.reply(401)
        try:
            event = json.loads(body)
        except ValueError:
            return self.reply(400)
        if first_time(headers.get("x-eagent-delivery", "") + ":" + headers.get("x-eagent-timestamp", "")
                      if event.get("type") == "webhook.test" else event.get("id", "")):
            WORK.put(event)
        self.reply(204)

    def reply(self, status):
        self.send_response(status)
        self.send_header("content-length", "0")
        self.end_headers()

    def log_message(self, *args):        # quiet: the worker prints what matters
        pass


def worker():
    while True:
        event = WORK.get()
        try:
            handle(event)
        except Exception as e:            # one bad event must not stop the rest
            print(f"handling {event.get('type')} failed: {e}", file=sys.stderr, flush=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8099)
    ap.add_argument("--path", default="/eagent")
    args = ap.parse_args()
    Receiver.secret = os.environ.get("EAGENT_WEBHOOK_SECRET", "")
    Receiver.path_expected = args.path
    if not Receiver.secret:
        sys.exit("set EAGENT_WEBHOOK_SECRET (from the webhook's creation)")
    threading.Thread(target=worker, daemon=True).start()
    print(f"eagent webhook receiver on :{args.port}{args.path}", flush=True)
    ThreadingHTTPServer(("0.0.0.0", args.port), Receiver).serve_forever()


if __name__ == "__main__":
    main()
