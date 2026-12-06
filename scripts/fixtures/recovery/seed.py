#!/usr/bin/env python3
"""Writes <files> made-up transcripts of about <kilobytes> each under <directory>, so a server
started on them holds what a server on a used machine holds: `<directory> <files> <kilobytes>`."""
import json
import os
import random
import sys
import uuid
from datetime import datetime, timedelta, timezone

directory, files, kilobytes = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
random.seed(7)
words = ("build test server watchdog needle memory kernel group thread stall answer "
         "listen swap restart journal turn chat process actor signal").split()
project = os.path.join(directory, "-rig-project")
os.makedirs(project, exist_ok=True)
began = datetime.now(timezone.utc) - timedelta(days=30)
for number in range(files):
    session = str(uuid.uuid4())
    at = began + timedelta(minutes=number * 7)
    lines, size = [], 0
    while size < kilobytes * 1024:
        at += timedelta(seconds=40)
        stamp = at.strftime("%Y-%m-%dT%H:%M:%S.000Z")
        ask = " ".join(random.choice(words) for _ in range(30))
        said = " ".join(random.choice(words) for _ in range(400))
        pair = [
            {"type": "user", "uuid": str(uuid.uuid4()), "sessionId": session, "cwd": "/rig/project",
             "timestamp": stamp, "message": {"role": "user", "content": ask}},
            {"type": "assistant", "uuid": str(uuid.uuid4()), "sessionId": session, "timestamp": stamp,
             "message": {"model": "claude-fable-5-2", "role": "assistant",
                         "content": [{"type": "text", "text": said}]}},
        ]
        for line in pair:
            text = json.dumps(line)
            lines.append(text)
            size += len(text) + 1
    lines.append(json.dumps({"type": "system", "subtype": "turn_duration", "uuid": str(uuid.uuid4())}))
    with open(os.path.join(project, session + ".jsonl"), "w") as out:
        out.write("\n".join(lines) + "\n")
