#!/usr/bin/env bash
# The server's self-recovery, on real systemd and a real kernel, against work that takes the
# machine: each stage starts the server as a user service of its own, on a port and a state
# folder of its own, with a stand-in for the claude CLI that holds memory and burns processor
# time on request, and says what the server did about it.
#
#   scripts/test-recovery.sh            every stage
#   scripts/test-recovery.sh answers    one of: apart answers relief limit wedge frozen stop settings
#
# BRIDGE_TEST_BIN names the program. Without it the release build is made and used, because an
# optimized build is what ships and is not the debug one made faster: 1.53.0's watchdog saw a
# wedged store in a debug build and not in the released one.
# Needs systemd --user, python3 and curl. Every unit is this run's own by name and gone when it
# ends, the settings stage's unit file included; the hogs are sized in megabytes.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${BRIDGE_TEST_BIN:-$ROOT/.build/release/tailscode-server}"
FIXTURES="$ROOT/scripts/fixtures/recovery"
RIG="$(mktemp -d "${TMPDIR:-/tmp}/ts-recovery.XXXXXX")"
TAG="ts-recovery-$$"
PASSWORD="rig"
PORT=
FAILED=0
UNITS=()

say() { printf '%s\n' "$*"; }
pass() { say "  ok    $*"; }
fail() {
  say "  FAIL  $*"
  FAILED=$((FAILED + 1))
  [ -z "${UNIT:-}" ] || [ "${SHOWN:-}" = "$UNIT" ] || {
    SHOWN="$UNIT"
    journalctl --user -u "$UNIT" --no-pager -o cat -n 12 2>/dev/null | sed 's/^/        | /'
    api GET /recovery 2>/dev/null | cut -c1-600 | sed 's/^/        | /'
  }
}
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

cleanup() {
  for unit in "${UNITS[@]:-}"; do
    [ -n "$unit" ] || continue
    systemctl --user stop "$unit" >/dev/null 2>&1 || true
    systemctl --user reset-failed "$unit" >/dev/null 2>&1 || true
  done
  if [ -n "${SETTINGS_FILE:-}" ]; then
    rm -rf "$SETTINGS_FILE" "$SETTINGS_FILE.d"
    systemctl --user daemon-reload
  fi
  rm -rf "$RIG"
}
trap cleanup EXIT

[ -n "${BRIDGE_TEST_BIN:-}" ] || (cd "$ROOT" && swift build -c release >/dev/null)
[ -x "$BIN" ] || { echo "no program at $BIN" >&2; exit 2; }
systemctl --user show-environment >/dev/null 2>&1 || { say "no systemd user session here"; exit 2; }

# A port nothing listens on, asked of the kernel, so stages of two runs can stand side by side.
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }

# start <name> <systemd properties…> -- <NAME=value…>: the server as a service of its own.
start() {
  local name="$TAG-$1" props=() envs=()
  shift
  while [ "$1" != "--" ]; do props+=(-p "$1"); shift; done
  shift
  PORT="$(free_port)"
  STATE="$RIG/$name"
  mkdir -p "$STATE/home" "$STATE/projects" "$STATE/work"
  for pair in "$@"; do envs+=(--setenv="$pair"); done
  systemd-run --user --quiet --unit="$name" -p Restart=always -p RestartSec=1 -p TimeoutStopSec=15 \
    "${props[@]}" \
    --setenv=HOME="$STATE/home" --setenv=PATH=/usr/bin:/bin --setenv=RECOVERY_RIG="$STATE" \
    --setenv=BRIDGE_PORT="$PORT" --setenv=BRIDGE_BIND=127.0.0.1 --setenv=BRIDGE_PASSWORD="$PASSWORD" \
    --setenv=BRIDGE_STORE="$STATE/sessions.json" --setenv=BRIDGE_STATE_DIR="$STATE" \
    --setenv=BRIDGE_PROJECTS="$STATE/projects" --setenv=BRIDGE_WORKDIR="$STATE/work" \
    --setenv=BRIDGE_CLAUDE="$FIXTURES/fake-claude" --setenv=BRIDGE_TAILSCALE=/usr/bin/false \
    --setenv=BRIDGE_MODEL=sonnet --setenv=BRIDGE_EFFORT=medium --setenv=BRIDGE_SERVICE_SETTINGS=0 \
    "${envs[@]}" "$BIN"
  UNIT="$name"
  UNITS+=("$name")
  URL="http://127.0.0.1:$PORT"
  await_health 40 || { fail "$name never answered"; return 1; }
}

api() {
  local method="$1" path="$2" body="${3:-}"
  if [ -n "$body" ]; then
    curl -s -m 20 -u "claude:$PASSWORD" -X "$method" -H 'Content-Type: application/json' -d "$body" "$URL$path"
  else
    curl -s -m 20 -u "claude:$PASSWORD" -X "$method" "$URL$path"
  fi
}

await_health() {
  local tries="$1"
  while [ "$tries" -gt 0 ]; do
    [ "$(curl -s -m 2 -u "claude:$PASSWORD" "$URL/health" 2>/dev/null)" = "ok" ] && return 0
    tries=$((tries - 1))
    sleep 0.5
  done
  return 1
}

# await <seconds> <condition>: true as soon as the condition holds, false once the time is up.
await() {
  local until=$(( $(date +%s) + $1 ))
  while [ "$(date +%s)" -lt "$until" ]; do
    eval "$2" && return 0
    sleep 1
  done
  return 1
}

field() { python3 -c 'import json,sys; d=json.load(sys.stdin)
for k in sys.argv[1].split("."):
    d = d[int(k)] if isinstance(d, list) else d.get(k)
    if d is None: break
print("" if d is None else d)' "$1"; }

new_chat() {
  local id
  id="$(api POST /sessions '{}' | field id)"
  [ -n "$id" ] || fail "could not open a chat"
  printf '%s' "$id"
}
send() { api POST "/sessions/$1/message" "{\"text\":\"$2\"}" >/dev/null; }
main_pid() { systemctl --user show "$UNIT" -p MainPID --value; }
group_of() { sed 's/^0:://' "/proc/$1/cgroup" 2>/dev/null; }
pids_named() { pgrep -f "$1" | while read -r pid; do group_of "$pid" | grep -q "$UNIT" && echo "$pid"; done; true; }
stop_unit() { systemctl --user stop "$UNIT" >/dev/null 2>&1 || true; systemctl --user reset-failed "$UNIT" >/dev/null 2>&1 || true; }
probe() { systemd-run --user --quiet --wait --pipe --collect python3 "$FIXTURES/probe.py" "$URL$1" "$PASSWORD" "$2"; }

stage_apart() {
  say "apart: the server in a group of its own, each chat's processes in theirs"
  start apart Delegate=yes NotifyAccess=main -- BRIDGE_RELIEF=0 || return
  local chat server claude facts
  chat="$(new_chat)"
  send "$chat" "hog 32 1 30"
  await 15 '[ -n "$(pids_named hog.py)" ]' || true
  server="$(main_pid)"
  claude="$(pids_named fake-claude | head -1)"
  check "the server stands in the server group" '[[ "$(group_of "$server")" == */'"$UNIT"'.service/server ]]'
  check "the chat's CLI stands in the chat's group" '[[ "$(group_of "$claude")" == */'"$UNIT"'.service/work/'"$chat"' ]]'
  check "what the CLI started stands there too" '[[ "$(group_of "$(pids_named hog.py | head -1)")" == */work/'"$chat"' ]]'
  facts="$(tail -1 "$STATE/claude-facts.jsonl")"
  check "the CLI is the first the kernel ends for memory" '[ "$(field oom_score_adj <<<"$facts")" = 600 ]'
  check "the CLI can be asked to stop" '[ "$(field ignores_sigterm <<<"$facts")" = False ]'
  check "the server is never swapped out" '[ "$(cat /sys/fs/cgroup"$(group_of "$server")"/memory.swap.max)" = 0 ]'
  check "GET /recovery says apart and lists the chat" \
    '[ "$(api GET /recovery | field apart)" = True ] && await 10 "api GET /recovery | grep -q $chat"'
  stop_unit
}

tell() { awk '{printf "%d asked, %d unanswered, median %s ms, p99 %s ms, worst %s ms", $1,$2,$3,$4,$5}' <<<"$1"; }

# One measurement: a server holding 200 MB of transcripts, a chat whose work takes 1 GB against a
# 256 MB limit and every processor twice over, and the chat list and a search asked meanwhile.
measure() {
  local name="$1" chat list
  shift
  SEED="$RIG/seed-projects"
  [ -d "$SEED" ] || python3 "$FIXTURES/seed.py" "$SEED" 400 500
  start "$name" "$@" BRIDGE_PROJECTS="$SEED" BRIDGE_RELIEF=0 BRIDGE_WATCHDOG=0 || return
  await 60 '[ "$(api GET "/sessions" | grep -o "\"id\"" | wc -l)" -ge 400 ]' || fail "$name never listed its transcripts"
  chat="$(new_chat)"; send "$chat" "hog 1024 $(( $(nproc) * 2 )) 70"; sleep 10
  list="$(probe /sessions 25)"
  SEARCH="$(probe "/search?q=needle&limit=50" 25)"
  LIST="$list"
  stop_unit
}

# The same work under the old arrangement (one group, its limits on the server too) and the new.
stage_answers() {
  say "answers: the chat list and a search, asked every 50 ms while a chat's work takes the machine"
  measure answers-old MemoryHigh=256M MemoryMax=4G CPUWeight=idle -- BRIDGE_WORK_GROUPS=0 || return
  local old_list="$LIST" old_search="$SEARCH"
  measure answers-new Delegate=yes NotifyAccess=main MemoryMax=4G CPUWeight=10 -- \
    BRIDGE_WORK_MEMORY_HIGH=256M BRIDGE_WORK_CPU=idle || return
  say "        chat list, one group (before):  $(tell "$old_list")"
  say "        chat list, apart (now):         $(tell "$LIST")"
  say "        search, one group (before):     $(tell "$old_search")"
  say "        search, apart (now):            $(tell "$SEARCH")"
  check "every question answered" '[ "$(awk "{print \$2}" <<<"$LIST")" = 0 ] && [ "$(awk "{print \$2}" <<<"$SEARCH")" = 0 ]'
  check "chat list p99 under 250 ms" 'awk "{exit !(\$4 < 250)}" <<<"$LIST"'
}

stage_relief() {
  say "relief: a chat whose work stalls on memory is ended, alone, and goes on by itself once it is quiet"
  start relief Delegate=yes NotifyAccess=main MemoryMax=4G -- \
    BRIDGE_WORK_MEMORY_HIGH=192M BRIDGE_WORK_SWAP_MAX=64M BRIDGE_PICK_UP=8 || return
  local hungry idle server before
  idle="$(new_chat)"; send "$idle" "hello"
  hungry="$(new_chat)"; send "$hungry" "hog 1024 0 600"
  await 15 '[ -n "$(pids_named hog.py)" ]' || true
  server="$(main_pid)"
  before="$(pids_named fake-claude | wc -l)"
  check "the hog is ended within two minutes" 'await 120 "[ -z \"\$(pids_named hog.py)\" ]"'
  check "the server is the same process" '[ "$(main_pid)" = "$server" ]'
  check "the other chat's CLI is still there" '[ "$(pids_named fake-claude | wc -l)" = $((before - 1)) ]'
  check "GET /recovery tells of it" 'api GET /recovery | grep -q "\"kind\":\"ended\""'
  check "the chat says it was paused" 'await 15 "api GET /sessions/$hungry | grep -q \"Paused this chat\""'
  check "it is pending in the list and goes on by itself" 'await 10 "api GET /sessions | grep -q \"\\\"picksUp\\\":true\""'
  check "it is not pinned" '! api GET /sessions | grep -q "\"pinned\":true"'
  check "it is picked up unasked, and its model told why it stopped" \
    'await 180 "grep -q \"did not end by itself\" \"$STATE/prompts.log\""'
  check "it is pending no more" 'await 15 "! api GET /sessions | grep -q \"\\\"pending\\\"\""'
  stop_unit
}

stage_limit() {
  say "limit: a chat the kernel ends at the work's hard limit is told so, and the server goes on"
  start limit Delegate=yes NotifyAccess=main -- \
    BRIDGE_WORK_MEMORY_HIGH=max BRIDGE_WORK_MEMORY_MAX=256M BRIDGE_WORK_SWAP_MAX=16M || return
  local chat server
  chat="$(new_chat)"; send "$chat" "hog 1024 0 600"
  server="$(main_pid)"
  check "the chat says the machine ended it" 'await 40 "api GET /sessions/$chat | grep -q \"reached the limit on their memory\""'
  check "it is pending in the list" 'await 15 "api GET /sessions | grep -q \"\\\"pending\\\"\""'
  check "the hog is gone" '[ -z "$(pids_named hog.py)" ]'
  check "the server is the same process" '[ "$(main_pid)" = "$server" ]'
  check "GET /recovery tells of it" 'await 10 "api GET /recovery | grep -q \"\\\"kind\\\":\\\"out-of-memory\\\"\""'
  stop_unit
}

stage_wedge() {
  say "wedge: a server whose actors stop running ends itself and is started again"
  start wedge Delegate=yes NotifyAccess=main -- BRIDGE_WATCHDOG=15 BRIDGE_REHEARSE_WEDGE=10 || return
  local first chat
  first="$(main_pid)"
  chat="$(new_chat)"; send "$chat" "hog 16 0 600"
  check "it is started again within 75 s" 'await 75 "[ \"\$(main_pid)\" != \"$first\" ] && [ \"\$(main_pid)\" != 0 ]"'
  check "the turn it cut off is picked up without being asked" 'await 20 "grep -q \"You were interrupted\" \"$STATE/prompts.log\""'
  check "it wrote down why" 'grep -q "its actors do not run" "$STATE/watchdog.log"'
  check "it listed its threads" 'grep -q "threads:" "$STATE/watchdog.log"'
  if [ -x /usr/bin/eu-stack ]; then
    check "it saved every thread's stack" '[ -s "$STATE/watchdog-stacks.txt" ] && grep -q "holdForGood" "$STATE/watchdog-stacks.txt"'
  fi
  check "the new one answers" 'await_health 20'
  check "it noted that it ended itself" '[ -s "$STATE/watchdog-endings.json" ]'
  stop_unit
}

# A unit as an installer before this wrote it: the server adds what it needs beside it and takes
# one start to be under it. The unit lives where systemd reads a person's own, under a name of
# this run's, and is removed with its drop-in when the stage ends.
stage_settings() {
  say "settings: a unit from an earlier installer is brought up to date by the server itself"
  local config="${XDG_CONFIG_HOME:-$HOME/.config}" name="$TAG-settings"
  local file="$config/systemd/user/$name.service"
  PORT="$(free_port)"; STATE="$RIG/$name"; UNIT="$name"; URL="http://127.0.0.1:$PORT"
  mkdir -p "$STATE/home" "$STATE/projects" "$STATE/work" "$config/systemd/user"
  printf '%s\n' '#!/usr/bin/env bash' \
    "export HOME='$STATE/home' XDG_CONFIG_HOME='$config' PATH=/usr/bin:/bin RECOVERY_RIG='$STATE'" \
    "export BRIDGE_PORT=$PORT BRIDGE_BIND=127.0.0.1 BRIDGE_PASSWORD=$PASSWORD BRIDGE_STORE='$STATE/sessions.json'" \
    "export BRIDGE_STATE_DIR='$STATE' BRIDGE_PROJECTS='$STATE/projects' BRIDGE_WORKDIR='$STATE/work'" \
    "export BRIDGE_CLAUDE='$FIXTURES/fake-claude' BRIDGE_TAILSCALE=/usr/bin/false BRIDGE_MODEL=sonnet BRIDGE_EFFORT=medium" \
    "exec '$BIN'" >"$STATE/run.sh"
  chmod 755 "$STATE/run.sh"
  printf '%s\n' '[Unit]' 'Description=tailscode-server recovery test' '' '[Service]' 'Type=simple' \
    "ExecStart=$STATE/run.sh" 'Restart=always' 'RestartSec=1' 'TimeoutStopSec=15' >"$file"
  UNITS+=("$name")
  SETTINGS_FILE="$file"
  systemctl --user daemon-reload
  systemctl --user start "$name"
  check "the drop-in is written" 'await 20 "[ -s \"$file.d/10-self-recovery.conf\" ]"'
  check "the service is the server's own to divide" 'await 20 "[ \"\$(systemctl --user show $name -p Delegate --value)\" = yes ]"'
  check "it answers" 'await_health 40'
  check "it stands in the server group" 'await 10 "[[ \"\$(group_of \$(main_pid))\" == */$name.service/server ]]"'
  check "it took one start to get there, not a loop" '[ "$(systemctl --user show "$name" -p NRestarts --value)" = 1 ]'
  stop_unit
}

stage_frozen() {
  say "frozen: a server stopped whole is ended by systemd and started again"
  start frozen Delegate=yes NotifyAccess=main WatchdogSignal=SIGKILL -- BRIDGE_WATCHDOG=15 || return
  local first
  first="$(main_pid)"
  sleep 3
  kill -STOP "$first"
  check "it is started again within 60 s" 'await 60 "[ \"\$(main_pid)\" != \"$first\" ] && [ \"\$(main_pid)\" != 0 ]"'
  check "the new one answers" 'await_health 20'
  stop_unit
}

stage_stop() {
  say "stop: asked to stop with a stream open and a turn running, it goes at once and the turn is kept"
  start stop Delegate=yes NotifyAccess=main -- BRIDGE_RELIEF=0 || return
  local chat began took
  chat="$(new_chat)"; send "$chat" "hog 16 0 600"
  curl -s -N -m 120 -u "claude:$PASSWORD" "$URL/stream" >/dev/null 2>&1 &
  await 15 '[ -n "$(pids_named hog.py)" ]' || true
  began="$(date +%s.%N)"
  systemctl --user restart "$UNIT"
  took="$(awk -v a="$began" -v b="$(date +%s.%N)" 'BEGIN{printf "%.2f", b-a}')"
  say "        restart took ${took}s"
  check "the restart took under 8 s" 'awk -v t="$took" "BEGIN{exit !(t < 8)}"'
  check "it did not have to be killed" '! journalctl --user -u "$UNIT" --no-pager -o cat | grep -q "timed out"'
  check "the new one answers" 'await_health 30'
  check "the turn it had open reads as interrupted" 'await 15 "[ -n \"\$(api GET /sessions/$chat | field interruption.turnID)\" ]"'
  kill %1 2>/dev/null || true
  stop_unit
}

STAGES=("$@")
[ "${#STAGES[@]}" -gt 0 ] || STAGES=(apart answers relief limit wedge frozen stop settings)
for stage in "${STAGES[@]}"; do "stage_$stage"; done
if [ "$FAILED" -gt 0 ]; then say "recovery: $FAILED failed"; exit 1; fi
say "recovery: all passed"
