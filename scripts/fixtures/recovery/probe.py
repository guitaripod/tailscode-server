#!/usr/bin/env python3
"""Asks a server a question every 50 ms for <seconds> and says how long the answers took:
`<url> <password> <seconds>` prints `count failures p50 p99 max` with the times in milliseconds."""
import base64
import sys
import time
import urllib.request

url, password, seconds = sys.argv[1], sys.argv[2], float(sys.argv[3])
token = base64.b64encode(("claude:" + password).encode()).decode()
times, failures = [], 0
until = time.time() + seconds
while time.time() < until:
    began = time.time()
    try:
        request = urllib.request.Request(url, headers={"Authorization": "Basic " + token})
        urllib.request.urlopen(request, timeout=20).read()
    except Exception:
        failures += 1
    times.append((time.time() - began) * 1000)
    time.sleep(max(0, 0.05 - (time.time() - began)))
times.sort()


def pick(share):
    return round(times[min(len(times) - 1, int(len(times) * share))], 1)


print(len(times), failures, pick(0.5), pick(0.99), round(times[-1], 1))
