#!/usr/bin/env python3
"""An agent whose own program states its models' windows, the way Oh My Pi's and opencode's do.

Over ACP it is fake-acp-agent.py, which refuses any method ACP does not have. A file named
`silent` in FAKE_WINDOWS_SWITCH's folder makes the listing fail."""
import json
import os
import runpy
import sys

LIMITS = {"fast": 131072, "deep": 524288, "unstated": None}
PADDING = "x" * 200_000


def oh_my_pi():
    return {"models": [{"selector": name, "id": name, "contextWindow": limit, "note": PADDING}
                       for name, limit in LIMITS.items()]}


def opencode():
    return {"data": [{"id": name, "providerID": "door", "limit": {"context": limit, "output": 1}}
                     for name, limit in LIMITS.items()]}


here = os.path.dirname(os.path.abspath(__file__))
asked = sys.argv[1:]
if asked == ["models", "--json"]:
    if os.path.exists(os.path.join(os.environ.get("FAKE_WINDOWS_SWITCH", "/nonexistent"), "silent")):
        sys.exit(1)
    print(json.dumps(oh_my_pi()))
elif asked == ["api", "--standalone", "GET", "/api/model"]:
    print(json.dumps(opencode()))
else:
    runpy.run_path(os.path.join(here, "fake-acp-agent.py"), run_name="__main__")
