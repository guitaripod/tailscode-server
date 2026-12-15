import json
import sys

LEVELS = {
    "fast": ["low", "high"],
    "deep": ["low", "medium", "high", "xhigh", "max"],
    "plain": ["none", "high", "max"],
    "bare": [],
}

MODELS = [{"value": "fast", "name": "Fast"},
          {"value": "deep", "name": "Deep"},
          {"value": "plain", "name": "Plain"},
          {"value": "bare", "name": "Bare"}]

sessions = {}


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def config(session_id):
    model = sessions.get(session_id, {}).get("model", "fast")
    options = [
        {"id": "model", "name": "Model", "category": "model", "type": "select",
         "currentValue": model, "options": MODELS},
    ]
    if LEVELS[model]:
        options.append(
            {"id": "effort", "name": "Effort", "category": "thought_level", "type": "select",
             "currentValue": "default",
             "options": [{"value": level, "name": level.capitalize()} for level in LEVELS[model]]
             + [{"value": "default", "name": "Default"}]})
    return options


def main():
    request = None
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        request = json.loads(line)
        method = request.get("method")
        params = request.get("params") or {}
        request_id = request.get("id")
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": request_id, "result": {
                "protocolVersion": 1,
                "agentInfo": {"name": "fake-effort-models", "version": "1.0.0"},
                "agentCapabilities": {"loadSession": True}}})
        elif method == "session/new":
            session_id = "effort-%d" % (len(sessions) + 1)
            sessions[session_id] = {"model": "fast"}
            send({"jsonrpc": "2.0", "id": request_id, "result": {
                "sessionId": session_id, "configOptions": config(session_id)}})
        elif method == "session/set_config_option":
            session_id = params.get("sessionId")
            state = sessions.setdefault(session_id, {"model": "fast"})
            if params.get("configId") == "model" and params.get("value") == "plain" and not state.get("lagged"):
                state["lagged"] = True
            else:
                state[params.get("configId")] = params.get("value")
            send({"jsonrpc": "2.0", "id": request_id, "result": {
                "configOptions": config(session_id)}})
        elif request_id is not None:
            send({"jsonrpc": "2.0", "id": request_id,
                  "error": {"code": -32601, "message": "Method not found"}})


main()
