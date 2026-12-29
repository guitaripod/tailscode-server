#!/usr/bin/env bash
# Two servers of one person, as two real processes: a file only B has, asked of A, comes back the
# same to the byte; a file nobody has is still missing; and A goes on answering when B hangs or is
# gone. Each has a home, a store, a port and a password of its own, and nothing of the machine's
# own server is read or touched.
#
#   scripts/test-fusion.sh
#
# BRIDGE_TEST_BIN names the program; without it the debug build is made and used.
# FUSION_MEGABYTES sets how large the film is (64). Needs python3 and curl.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${BRIDGE_TEST_BIN:-$ROOT/.build/debug/tailscode-server}"
MEGABYTES="${FUSION_MEGABYTES:-64}"
RIG="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/ts-fusion.XXXXXX")" && pwd -P)"
FAILED=0
PID_A=
PID_B=

pass() { printf '  ok    %s\n' "$*"; }
fail() { printf '  FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }
same() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: wanted '$2', got '$3'"; fi; }
within() { if python3 -c "import sys; sys.exit(not float('$3') <= $2)"; then pass "$1 (${3}s)"; else fail "$1: ${3}s, over $2"; fi; }

cleanup() {
  for pid in $PID_A $PID_B; do
    kill -CONT "$pid" 2>/dev/null
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
  done
  rm -rf "$RIG"
}
trap cleanup EXIT

[ -n "${BRIDGE_TEST_BIN:-}" ] || (cd "$ROOT" && swift build >/dev/null) || exit 2
[ -x "$BIN" ] || { echo "no program at $BIN" >&2; exit 2; }

free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
sha() { python3 -c 'import hashlib,sys
h=hashlib.sha256()
while b:=sys.stdin.buffer.read(1<<20): h.update(b)
print(h.hexdigest())'; }
json() { python3 -c "import json,sys; print(json.load(sys.stdin)$1)"; }

# The settings of server $1, on port $2 with password $3, and nothing of this shell's.
settings() {
  printf '%s\n' "HOME=$RIG/$1/home" "CFFIXED_USER_HOME=$RIG/$1/home" "PATH=$PATH" "BRIDGE_PORT=$2" \
    "BRIDGE_BIND=127.0.0.1" "BRIDGE_PASSWORD=$3" "BRIDGE_STORE=$RIG/$1/state/sessions.json" \
    "BRIDGE_STATE_DIR=$RIG/$1/state" "BRIDGE_PROJECTS=$RIG/$1/projects" "BRIDGE_WORKDIR=$RIG/$1/work" \
    "BRIDGE_TAILNET_AUTH=off" "BRIDGE_TAILSCALE=/usr/bin/false" "BRIDGE_SERVICE_SETTINGS=0" \
    "BRIDGE_WATCHDOG=0" "BRIDGE_CLAUDE=/usr/bin/false"
}

# Runs the program as server $1 with the rest of the words. What a second machine has is out of
# sight of the first there; on a Mac a sandbox does as much for paths written in full.
as_server() {
  local name="$1" port="$2" password="$3" envs=() line
  shift 3
  mkdir -p "$RIG/$name/home" "$RIG/$name/state" "$RIG/$name/projects"
  while IFS= read -r line; do envs+=("$line"); done < <(settings "$name" "$port" "$password")
  if [ "$name" = a ] && [ -x /usr/bin/sandbox-exec ]; then
    exec env -i "${envs[@]}" /usr/bin/sandbox-exec \
      -p "(version 1)(allow default)(deny file-read* (subpath \"$RIG/b\"))" "$BIN" "$@"
  fi
  exec env -i "${envs[@]}" "$BIN" "$@"
}

PORT_A="$(free_port)"
PORT_B="$(free_port)"
KEY_A="alpha-$RANDOM$RANDOM"
KEY_B="bravo-$RANDOM$RANDOM"
A="http://127.0.0.1:$PORT_A"
B="http://127.0.0.1:$PORT_B"

start_a() { (as_server a "$PORT_A" "$KEY_A") >>"$RIG/a.log" 2>&1 & PID_A=$!; await "$A" "$KEY_A"; }
start_b() { (as_server b "$PORT_B" "$KEY_B") >>"$RIG/b.log" 2>&1 & PID_B=$!; await "$B" "$KEY_B"; }
await() {
  local tries=80
  while [ "$tries" -gt 0 ]; do
    [ "$(curl -s -m 2 -u "claude:$2" "$1/health")" = ok ] && return 0
    tries=$((tries - 1))
    sleep 0.25
  done
  fail "$1 never answered"
  tail -20 "$RIG"/*.log
  exit 1
}

a() { curl -s -m 60 -u "claude:$KEY_A" "$@"; }
code() { a -o /dev/null -w '%{http_code}' "$@"; }
seconds() { a -o /dev/null -w '%{time_total}' "$@"; }
raw() { python3 -c 'import sys,urllib.parse; print(sys.argv[1]+"/files/raw?path="+urllib.parse.quote(sys.argv[2],safe=""))' "$A" "$1"; }

mkdir -p "$RIG/b/home/clips" "$RIG/b/state/attachments/S-1" "$RIG/a/home"
FILM="$RIG/b/home/clips/film één.mp4"
python3 - "$FILM" "$MEGABYTES" <<'PY'
import os, sys
with open(sys.argv[1], "wb") as film:
    for _ in range(int(sys.argv[2])): film.write(os.urandom(1 << 20))
PY
python3 - "$RIG/b/home/clips/picture.png" <<'PY'
import os, struct, sys, zlib
side = 900
rows = b"".join(b"\0" + os.urandom(side * 3) for _ in range(side))
def chunk(kind, data): return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
open(sys.argv[1], "wb").write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", side, side, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(rows, 1)) + chunk(b"IEND", b""))
PY
printf 'only B has this, é and all\n' >"$RIG/b/home/clips/note.txt"
: >"$RIG/b/home/clips/empty.txt"
printf 'no scene, only bytes' >"$RIG/b/home/clips/cube.usdz"
head -c 300000 /dev/urandom >"$RIG/b/state/attachments/S-1/shot.png"
printf 'the one on A\n' >"$RIG/a/home/both.txt"
printf 'the one on B\n' >"$RIG/b/home/both.txt"
WHOLE="$(sha <"$FILM")"

printf 'before they are linked\n'
start_b
start_a
same "a file B has is missing on A" 404 "$(code "$(raw "~/clips/note.txt")")"
same "nobody is linked" "[]" "$(a "$A/fusion" | json '["servers"]')"

printf 'linking\n'
LINK="tailscode://connect?v=1&host=127.0.0.1&port=$PORT_B&agent=claude&name=bee"
(as_server a "$PORT_A" "$KEY_A" link "$LINK&key=wrong") >/dev/null 2>&1 && fail "a wrong password is linked" || pass "a wrong password is refused at once"
SAID="$(as_server a "$PORT_A" "$KEY_A" link "$LINK&key=$KEY_B" 2>&1)"
case "$SAID" in Linked*) pass "one command links them" ;; *) fail "link said: $SAID" ;; esac
case "$SAID$(as_server a "$PORT_A" "$KEY_A" link)" in *"$KEY_B"*) fail "link shows the password" ;; *) pass "link shows no password" ;; esac
MODE="$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$RIG/a/state/linked-servers.json")"
same "the link is its owner's alone to read" 0o600 "$MODE"
(as_server b "$PORT_B" "$KEY_B" link "tailscode://connect?v=1&host=127.0.0.1&port=$PORT_A&agent=claude&name=ay&key=$KEY_A") >/dev/null || fail "B links A"
kill "$PID_A"; wait "$PID_A" 2>/dev/null; start_a
same "A says B is linked" "linked" "$(a "$A/fusion" | json '["servers"][0]["state"]')"

printf 'a file only B has, asked of A\n'
PLACES=("~/clips/film één.mp4")
[ -x /usr/bin/sandbox-exec ] && PLACES+=("$FILM")
for place in "${PLACES[@]}"; do
  url="$(raw "$place")"
  want="$(python3 -c 'import sys; f=open(sys.argv[1],"rb"); f.seek(12345678); sys.stdout.buffer.write(f.read(5000001))' "$FILM" | sha)"
  same "a range of the film" "$want" "$(a -r 12345678-17345678 "$url" | sha)"
  same "the film whole, a range from its start" "$WHOLE" "$(a -r 0- "$url" | sha)"
  version="$(a -r 0-0 -D - -o /dev/null "$url" | tr -d '\r' | awk 'tolower($1) == "x-file-version:" { print $2 }')"
  same "a fused read names the file's version" "$((MEGABYTES << 20))" "${version%%-*}"
  ticket="$(a -X POST -H 'Content-Type: application/json' -d "$(python3 -c 'import json,sys; print(json.dumps({"path": sys.argv[1]}))' "$place")" "$A/files/ticket")"
  same "a ticket knows its size" "$((MEGABYTES << 20))" "$(json '["size"]' <<<"$ticket")"
  PLAY="$A$(json '["url"]' <<<"$ticket")"
  same "the film on a ticket, no password" "$WHOLE" "$(curl -s -m 60 "$PLAY" | sha)"
  same "a range on a ticket" "$want" "$(curl -s -m 60 -r 12345678-17345678 "$PLAY" | sha)"
done
HEAD="$(a -r 0-9 -D - -o /dev/null "$(raw "~/clips/film één.mp4")" | tr -d '\r')"
case "$HEAD" in *206*"bytes 0-9/$((MEGABYTES << 20))"*) pass "a range is answered 206 with its place" ;; *) fail "range head: $HEAD" ;; esac
same "past the end is 416" 416 "$(code -r 99999999999- "$(raw "~/clips/film één.mp4")")"
same "a small file by content" "$(sha <"$RIG/b/home/clips/note.txt")" \
  "$(a "$A/files/content?path=~/clips/note.txt" | python3 -c 'import json,sys; sys.stdout.write(json.load(sys.stdin)["content"])' | sha)"
same "a small file whole, no range" "$(sha <"$RIG/b/home/clips/note.txt")" "$(a "$(raw "~/clips/note.txt")" | sha)"
same "an empty file is there" 200 "$(code "$(raw "~/clips/empty.txt")")"
same "a picture whole" "$(sha <"$RIG/b/home/clips/picture.png")" "$(a "$(raw "~/clips/picture.png")&rev=m1" | sha)"
SMALL="$(a "$(raw "~/clips/picture.png")&rev=m1&fit=256" | wc -c | tr -d ' ')"
if [ "$SMALL" -gt 0 ] && [ "$SMALL" -lt 1000000 ]; then pass "a picture cut to fit ($SMALL bytes)"; else fail "fit answered $SMALL bytes"; fi
MODEL="$(a -X POST -H 'Content-Type: application/json' -d '{"path": "~/clips/cube.usdz"}' "$A/files/model")"
if grep -q '"model"' <<<"$MODEL"; then
  TURN="$A$(json '["model"]["url"]' <<<"$MODEL")"
  if [ "$(curl -s -m 60 "$TURN" | wc -c)" -gt 0 ]; then pass "a 3D model, on tickets of A's own"; else fail "the model's ticket gave nothing"; fi
else
  case "$MODEL" in *'"reason"'*) pass "a 3D model, whose refusal is B's own: $MODEL" ;; *) fail "model said: $MODEL" ;; esac
fi
same "an attachment of a chat on B" "$(sha <"$RIG/b/state/attachments/S-1/shot.png")" "$(a "$A/attachments/S-1/shot.png" | sha)"

printf 'what stays as it was\n'
same "a file nobody has is missing" 404 "$(code "$(raw "/nobody/has/this.mp4")")"
within "and soon, with both linked to each other" 1.5 "$(seconds "$(raw "/nobody/has/that.mp4")")"
same "a file A has is A's" "the one on A" "$(a "$(raw "~/both.txt")")"
same "a film too large for a plain read is refused as at home" "$([ "$MEGABYTES" -gt 40 ] && echo 404 || echo 200)" "$(code "$(raw "~/clips/film één.mp4")")"
same "no password, no file" 401 "$(curl -s -o /dev/null -w '%{http_code}' "$(raw "~/clips/note.txt")")"
same "what a server asks is not passed on" 404 "$(code -H 'X-Tailscode-Fused: 1' "$(raw "~/clips/note.txt")")"
same "a folder on B is not offered for a chat on A" 404 "$(code "$A/files?path=$RIG/b/home/nowhere")"

printf 'B starts again\n'
kill "$PID_B"; wait "$PID_B" 2>/dev/null; start_b
sleep 0.5
same "a ticket from before goes on" "$want" "$(curl -s -m 60 -r 12345678-17345678 "$PLAY" | sha)"

printf 'B hangs, then is gone\n'
kill -STOP "$PID_B"
within "a file nobody else has, while B hangs" 5 "$(seconds "$(raw "/while/it/hangs")")"
within "and the next one" 0.5 "$(seconds "$(raw "/while/it/hangs/still")")"
kill -CONT "$PID_B"; kill "$PID_B"; wait "$PID_B" 2>/dev/null; PID_B=
within "a file nobody else has, B gone" 4 "$(seconds "$(raw "/when/it/is/gone")")"
same "which is not called missing, for nobody knows" 503 "$(code "$(raw "/when/it/is/gone")")"
same "and says who was not asked" "bee does not answer" "$(a "$(raw "/when/it/is/gone")" | json '["error"]')"
same "a file B was seen to have is worth trying again" 503 "$(code -r 0-9 "$(raw "~/clips/film één.mp4")")"
same "a ticket too" 503 "$(curl -s -o /dev/null -w '%{http_code}' "$PLAY")"
same "A still answers for itself" "the one on A" "$(a "$(raw "~/both.txt")")"
if grep -q "$KEY_A\|$KEY_B" "$RIG"/*.log; then fail "a password is in a log"; else pass "no password in a log"; fi

[ "$FAILED" -eq 0 ] && printf 'fusion: every check passed\n' || printf 'fusion: %s failed\n' "$FAILED"
[ "$FAILED" -eq 0 ]
