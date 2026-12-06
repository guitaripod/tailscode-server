#!/usr/bin/env python3
"""Holds <megabytes> of memory, writing to every page of it over and over so none can be put
away for long, beside <spinners> processes that only burn processor time, for <seconds>."""
import os
import sys
import time

megabytes, spinners, seconds = int(sys.argv[1]), int(sys.argv[2]), float(sys.argv[3])
until = time.time() + seconds
for _ in range(spinners):
    if os.fork() == 0:
        while time.time() < until:
            pass
        os._exit(0)
held = bytearray(megabytes << 20)
view = memoryview(held)
stamp = 0
while time.time() < until:
    stamp = (stamp + 1) & 255
    for offset in range(0, len(held), 4096):
        view[offset] = stamp
    time.sleep(0.01)
