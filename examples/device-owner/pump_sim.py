#!/usr/bin/env python3
"""A water pump that sends its readings to eagent every few seconds (Python's standard library only).

    pump_sim.py --seconds 60                 normal running
    pump_sim.py --seconds 90 --fault clog    the intake clogs: pressure falls, flow falls, temperature rises
"""
import argparse
import json
import os
import random
import time
import urllib.request


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--device", default="pump-02")
    ap.add_argument("--seconds", type=int, default=60)
    ap.add_argument("--every", type=float, default=10)
    ap.add_argument("--fault", choices=["clog"])
    a = ap.parse_args()
    url = "%s/api/devices/%s/metrics" % (os.environ["EAGENT_URL"], a.device)
    hdr = {"authorization": "Bearer " + os.environ["EAGENT_API_TOKEN"], "content-type": "application/json"}
    t0 = time.time()
    while time.time() - t0 < a.seconds:
        k = min(1.0, (time.time() - t0) / max(1, a.seconds * 0.5)) if a.fault else 0.0   # the fault grows
        m = {"pressure_bar": round(4.2 - 2.9 * k + random.uniform(-0.1, 0.1), 2),
             "flow_m3h": round(36 - 20 * k + random.uniform(-0.8, 0.8), 1),
             "temperature_c": round(48 + 30 * k + random.uniform(-0.5, 0.5), 1)}
        body = json.dumps({"ts": int(time.time() * 1000), "metrics": m}).encode()
        r = json.load(urllib.request.urlopen(urllib.request.Request(url, body, hdr), timeout=10))
        print("sent %s -> stored %s" % (m, r.get("stored")), flush=True)
        time.sleep(a.every)


if __name__ == "__main__":
    main()
