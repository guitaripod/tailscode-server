#!/usr/bin/env bash
#
# Somebody new's way to a first answer, on a computer that has nothing of tailscode-server's on it: a chat
# Claude Code wrote in a terminal moments ago, the one line the app gives to paste, and an answer sent to that
# chat while the installer still waits for a Tailscale that is not there. It installs for real, as a service,
# and leaves everything behind, so it is for a computer that is thrown away: a CI runner or a virtual machine.
# One that has a server or a Claude Code of its own is refused.
#
#   scripts/test-first-answer.sh /opt/homebrew/bin/claude [~/.config/claude]
#
# The argument is where the stand-in for Claude Code goes, which is what the ways of installing it differ in.
# In a folder of a Node version it is what npm leaves there, a script that starts with the node beside it. A
# second one is the folder it keeps its chats and its sign-in in, for people who moved that out of ~/.claude.
# INSTALLER names an install.sh that is not on master yet, and BRIDGE_RELEASE_BASE a release that is not
# published yet.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLAUDE="${1:?usage: scripts/test-first-answer.sh <where the stand-in for claude goes> [the folder it keeps its chats in]}"
OWN="${2:-$HOME/.claude}"
[ -z "${2:-}" ] || export CLAUDE_CONFIG_DIR="$OWN"
INSTALLER="${INSTALLER:-https://raw.githubusercontent.com/guitaripod/tailscode-server/master/install.sh}"
URL="http://127.0.0.1:4098"
PASSWORD="$(head -c 18 /dev/urandom | base64 | tr -d '/+=' | cut -c1-20)"
CHAT="a1000000-5f3a-4000-8000-000000000001"
WORDS="Yes, ship it"
WORK="$(mktemp -d)"
ANSWERED=""

say() { printf '%3ss  %s\n' "$SECONDS" "$*"; }

# The password goes into no log, though nobody can use it once this computer is gone.
die() {
  printf 'FAIL  %s\n' "$*" >&2
  sed "s/$PASSWORD/…/g; s/^/  the line  | /" "$WORK/line.log" 2>/dev/null | tail -40 >&2 || true
  if [ "$(uname -s)" = Darwin ]; then tail -20 "$HOME/.tailscode-server/bridge.log" 2>/dev/null
  else journalctl --user -u tailscode-server --no-pager -o cat -n 20 2>/dev/null
  fi | sed "s/$PASSWORD/…/g; s/^/  the server | /" >&2 || true
  [ -z "$ANSWERED" ] || api "$URL/sessions/$CHAT" | cut -c1-4000 | sed "s/$PASSWORD/…/g; s/^/  the chat   | /" >&2 || true
  [ -z "$ANSWERED" ] || tail -5 "$OWN/projects/-first-answer/$CHAT.jsonl" | cut -c1-600 | sed 's/^/  its file   | /' >&2 || true
  exit 1
}

listening() { (exec 3<>/dev/tcp/127.0.0.1/4098) 2>/dev/null; }

api() { curl -s -m 10 -u "claude:$PASSWORD" "$@"; }

# until_so <seconds> <what>: runs the function named by the rest until it says yes.
until_so() {
  local limit=$(( SECONDS + $1 )) what="$2"
  shift 2
  until "$@"; do
    [ "$SECONDS" -lt "$limit" ] || die "$what: not in time"
    sleep 0.5
  done
  say "$what"
}

healthy() { [ "$(api "$URL/health")" = ok ]; }
field() { api "$URL/$1" | python3 -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1]))' "$2"; }
lists_the_chat() { api "$URL/sessions" | grep -Fq "$CHAT"; }
has_answered() { api "$URL/sessions/$CHAT" | grep -Fq "You said: $WORDS"; }

for taken in "$HOME/.tailscode-server" "$HOME/.claude-bridge" "$HOME/.claude/projects" "$OWN/projects" "$CLAUDE" \
  "$(command -v claude || true)"; do
  [ ! -e "$taken" ] || die "$taken is there: this is for a computer that has none"
done
! listening || die "something answers on port 4098 here already"

AS=""
mkdir -p "$(dirname "$CLAUDE")" 2>/dev/null && [ -w "$(dirname "$CLAUDE")" ] || AS="sudo"
$AS mkdir -p "$(dirname "$CLAUDE")"
cp "$ROOT/scripts/fixtures/first-answer/fake-claude" "$WORK/claude"
case "$CLAUDE" in
  */node/*)
    printf '#!/bin/sh\nexec python3 "$@"\n' >"$(dirname "$CLAUDE")/node"
    chmod 755 "$(dirname "$CLAUDE")/node"
    sed '1s/python3/node/' "$ROOT/scripts/fixtures/first-answer/fake-claude" >"$WORK/claude" ;;
esac
$AS cp "$WORK/claude" "$CLAUDE"
$AS chmod 755 "$CLAUDE"

mkdir -p "$WORK/weather-cli" "$OWN/projects/-first-answer"
touch "$OWN/signed-in"
python3 - "$CHAT" "$WORK/weather-cli" >"$OWN/projects/-first-answer/$CHAT.jsonl" <<'CHAT_EOF'
import json, sys
from datetime import datetime, timezone
chat, folder = sys.argv[1:]
own = {"sessionId": chat, "cwd": folder, "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")}
said = {"role": "user", "content": "The forecast takes four seconds. Get it under one."}
answer = {"id": "msg_1", "role": "assistant", "model": "claude-opus-5-6", "stop_reason": "end_turn",
          "content": [{"type": "text", "text": "It answers in 0.61 s. Shall I ship it?"}]}
print(json.dumps({"type": "user", "uuid": chat + "-1", "message": said, **own}))
print(json.dumps({"type": "assistant", "uuid": chat + "-2", "parentUuid": chat + "-1", "message": answer, **own}))
CHAT_EOF

case "$INSTALLER" in
  http*) LINE="curl -fsSL $INSTALLER | BRIDGE_PASSWORD=$PASSWORD bash" ;;
  *) LINE="cat '$INSTALLER' | BRIDGE_PASSWORD=$PASSWORD bash" ;;
esac
FOLDER="$(dirname "$CLAUDE")"
export PATH="$PATH:$FOLDER"
SECONDS=0
if [ "$(uname -s)" = Darwin ]; then script -q /dev/null bash -c "$LINE" >"$WORK/line.log" 2>&1 </dev/null &
else script -qec "$LINE" /dev/null >"$WORK/line.log" 2>&1 </dev/null &
fi
until_so 180 "the server answers with the password that was in the line" healthy
say "version $(field status version), Claude Code found: $(field status claudeInstalled), signed in: $(field status authenticated)"
[ "$(field status claudeInstalled)" = True ] || die "the server does not find the Claude Code at $CLAUDE"
[ "$(field status authenticated)" = True ] || die "the server does not see that Claude Code is signed in"
until_so 20 "the terminal's chat is listed" lists_the_chat
TAKEN="$(api -o "$WORK/taken" -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
  -d "{\"text\": \"$WORDS\"}" "$URL/sessions/$CHAT/message")"
[ "$TAKEN" = 202 ] || die "the server did not take the answer ($TAKEN): $(cat "$WORK/taken")"
ANSWERED="yes"
until_so 30 "the answer went out and Claude Code answered it" has_answered
! grep -Fq "Waiting for Tailscale" "$WORK/line.log" || say "all of it while the installer waited for Tailscale"
printf 'ok    the first answer, with Claude Code at %s and its chats in %s\n' "$CLAUDE" "$OWN"
