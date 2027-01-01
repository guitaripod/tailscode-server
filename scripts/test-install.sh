#!/usr/bin/env bash
#
# Runs install.sh offline against a fake release served from this machine, with a throwaway HOME
# and a PATH that holds no swift and no git, and checks what a stranger's install would leave
# behind. Nothing here touches the real ~/.tailscode-server, a real service manager or the network:
# systemctl, launchctl and loginctl on the PATH are recording stand-ins.
#
#   scripts/test-install.sh

# shellcheck disable=SC2016,SC2086,SC2206
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
PASSED=0
FAILED=0
SERVER_PID=""

cleanup() {
  [ -z "$SERVER_PID" ] || kill -KILL "$SERVER_PID" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

pass() { PASSED=$(( PASSED + 1 )); printf 'ok    %s\n' "$1"; }
flunk() { FAILED=$(( FAILED + 1 )); printf 'FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/        /'; }

check() {
  local name="$1"
  shift
  if "$@"; then pass "$name"; else flunk "$name"; fi
}

has() { printf '%s' "$1" | grep -Fq -- "$2"; }

expect_has() {
  if has "$1" "$2"; then pass "$3"; else flunk "$3" "wanted: $2
got:
$(printf '%s' "$1" | tail -25)"; fi
}

expect_lacks() {
  if has "$1" "$2"; then flunk "$3" "did not want: $2"; else pass "$3"; fi
}

PLATFORM="$(uname -s | tr '[:upper:]' '[:lower:]')-$(uname -m)"
case "$PLATFORM" in
  linux-x86_64|linux-aarch64|darwin-arm64) ;;
  *) printf 'no prebuilt release exists for %s; nothing to test here\n' "$PLATFORM"; exit 0 ;;
esac

TOOLS="$TMP/tools"
mkdir -p "$TOOLS"
for tool in sh uname date mkdir mktemp curl tar awk sed head tr cut base64 df sha256sum shasum grep \
  cat chmod mv cp rm touch find dirname sleep hostname id tail ls strip stat gzip env; do
  path="$(command -v "$tool" 2>/dev/null || true)"
  [ -z "$path" ] || ln -s "$path" "$TOOLS/$tool"
done
BASH_BIN="$(command -v bash)"

check "the test PATH holds neither swift nor git" \
  bash -c "! PATH='$TOOLS' command -v swift && ! PATH='$TOOLS' command -v git"

FAKE="$TMP/fake/tailscode-server"
mkdir -p "$TMP/fake"
cat >"$FAKE" <<'FAKE_EOF'
#!/bin/sh
case "${1:-}" in
  --version) echo "${0##*/} 9.9.9" ;;
  pair)
    echo "$*" >"$BRIDGE_STATE_DIR/pair-args"
    if [ -f "$BRIDGE_STATE_DIR/pair-ok" ]; then echo "PAIRING-LINK tailscode://connect?v=1&fake=1"; exit 0; fi
    echo "unknown command" >&2
    exit 2 ;;
  *) echo "serving" ;;
esac
FAKE_EOF
chmod 755 "$FAKE"
touch -d '2001-01-01' "$FAKE"

WWW="$TMP/www"
mkdir -p "$WWW/good" "$WWW/badsum" "$WWW/noasset" "$WWW/nostart" "$WWW/bare" "$WWW/badscript"
CHANGELOG_FILE="$TMP/CHANGELOG.md"
cat >"$CHANGELOG_FILE" <<'CHANGELOG_EOF'
# Changelog

## Unreleased

- Not released yet.

## 9.9.9 — 2026-10-01

- The newest thing.

## 9.9.8 — 2026-09-01

- The thing before.
CHANGELOG_EOF
"$ROOT/scripts/package-release.sh" --binary "$FAKE" --version 9.9.9 --changelog "$CHANGELOG_FILE" --out "$WWW/good" >"$TMP/package.log" 2>&1
ASSET="tailscode-server-9.9.9-$PLATFORM.tar.gz"
printf '9.9.9\n' >"$WWW/good/latest.txt"
printf 'ok\n' >"$WWW/health"

check "the package script names the archive and its checksum" \
  test -f "$WWW/good/$ASSET" -a -f "$WWW/good/$ASSET.sha256"
check "the archive holds the program, the license and the installer, flat" \
  test "$(tar -tzf "$WWW/good/$ASSET" | LC_ALL=C sort | tr '\n' ' ')" = "LICENSE install.sh tailscode-server "
FORMER_ASSET="claude-bridge-9.9.9-$PLATFORM.tar.gz"
check "the same program is packed under its former name, with the same installer and its own checksum" \
  bash -c "test \"\$(tar -tzf '$WWW/good/$FORMER_ASSET' | LC_ALL=C sort | tr '\n' ' ')\" = 'LICENSE claude-bridge install.sh ' && tar -xzOf '$WWW/good/$FORMER_ASSET' install.sh | cmp -s - '$ROOT/install.sh' && cd '$WWW/good' && sha256sum -c '$FORMER_ASSET.sha256' >/dev/null"
check "packed under its former name the program answers to it" \
  bash -c "mkdir -p '$TMP/former-check' && tar -xzf '$WWW/good/$FORMER_ASSET' -C '$TMP/former-check' && test \"\$('$TMP/former-check/claude-bridge' --version)\" = 'claude-bridge 9.9.9'"
check "the installer in the archive is this one" \
  bash -c "tar -xzOf '$WWW/good/$ASSET' install.sh | cmp -s - '$ROOT/install.sh'"
check "the changelog asset starts at its own release and drops what is not released" \
  test "$(head -1 "$WWW/good/CHANGELOG-9.9.9.md")" = "## 9.9.9 — 2026-10-01" -a "$(grep -c Unreleased "$WWW/good/CHANGELOG-9.9.9.md")" = 0 -a "$(grep -c '^## ' "$WWW/good/CHANGELOG-9.9.9.md")" = 2
check "the package script refuses a version the changelog does not have" \
  bash -c "! '$ROOT/scripts/package-release.sh' --binary '$FAKE' --version 9.9.7 --changelog '$CHANGELOG_FILE' --out '$TMP/refused' >/dev/null 2>&1"
check "the notes alone can be written without building anything" \
  bash -c "'$ROOT/scripts/package-release.sh' --notes-only --version 9.9.8 --changelog '$CHANGELOG_FILE' --out '$TMP/notes' >/dev/null && test \"\$(head -1 '$TMP/notes/CHANGELOG-9.9.8.md')\" = '## 9.9.8 — 2026-09-01' && test \$(ls '$TMP/notes' | wc -l) -eq 1"
check "the checksum file verifies with sha256sum" \
  bash -c "cd '$WWW/good' && sha256sum -c '$ASSET.sha256' >/dev/null"

cp "$WWW/good/latest.txt" "$WWW/good/$ASSET" "$WWW/badsum/"
printf '%064d  %s\n' 0 "$ASSET" >"$WWW/badsum/$ASSET.sha256"
cp "$WWW/good/latest.txt" "$WWW/noasset/"
BARE="$TMP/bare"
mkdir -p "$BARE"
cp "$FAKE" "$BARE/tailscode-server"
tar -czf "$WWW/bare/$ASSET" -C "$BARE" tailscode-server
printf '%s  %s\n' "$(sha256sum "$WWW/bare/$ASSET" | cut -d' ' -f1)" "$ASSET" >"$WWW/bare/$ASSET.sha256"
cp "$WWW/good/latest.txt" "$WWW/bare/"
BADSCRIPT="$TMP/badscript"
mkdir -p "$BADSCRIPT"
cp "$FAKE" "$BADSCRIPT/tailscode-server"
printf 'if then fi (\n' >"$BADSCRIPT/install.sh"
tar -czf "$WWW/badscript/$ASSET" -C "$BADSCRIPT" tailscode-server install.sh
printf '%s  %s\n' "$(sha256sum "$WWW/badscript/$ASSET" | cut -d' ' -f1)" "$ASSET" >"$WWW/badscript/$ASSET.sha256"
cp "$WWW/good/latest.txt" "$WWW/badscript/"
cp "$WWW/good/latest.txt" "$WWW/nostart/"
BROKEN="$TMP/broken"
mkdir -p "$BROKEN"
printf '#!/bin/sh\nexit 3\n' >"$BROKEN/tailscode-server"
chmod 755 "$BROKEN/tailscode-server"
tar -czf "$WWW/nostart/$ASSET" -C "$BROKEN" tailscode-server
printf '%s  %s\n' "$(sha256sum "$WWW/nostart/$ASSET" | cut -d' ' -f1)" "$ASSET" >"$WWW/nostart/$ASSET.sha256"

python3 -u -m http.server 0 --bind 127.0.0.1 --directory "$WWW" >"$TMP/server.log" 2>&1 &
SERVER_PID=$!
SERVER_PORT=""
for _ in $(seq 1 50); do
  SERVER_PORT="$(sed -n 's/.*port \([0-9][0-9]*\).*/\1/p' "$TMP/server.log" | head -1)"
  [ -n "$SERVER_PORT" ] && break
  sleep 0.1
done
[ -n "$SERVER_PORT" ] || { echo "the fake release server did not start"; exit 1; }
SERVER="http://127.0.0.1:$SERVER_PORT"

CLOSED_PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"

SHIMS=""
HOME_COUNT=0
OUT=""
RC=0
STATE=""
HOME_DIR=""
SERVICE_LOG="$TMP/service.log"

fresh_home() {
  HOME_COUNT=$(( HOME_COUNT + 1 ))
  HOME_DIR="$TMP/home$HOME_COUNT"
  STATE="$HOME_DIR/state"
  SHIMS="$TMP/shims$HOME_COUNT"
  mkdir -p "$HOME_DIR" "$SHIMS"
  rm -f "$SERVICE_LOG"
}

shim() {
  printf '#!/bin/sh\n%s\n' "$2" >"$SHIMS/$1"
  chmod 755 "$SHIMS/$1"
}

recording_service_shims() {
  local name
  for name in systemctl loginctl launchctl; do
    shim "$name" "echo \"$name \$*\" >>'$SERVICE_LOG'
case \"\$*\" in
  *is-active*|*is-enabled*) exit 1;;
  *print*) [ -n \"\${LAUNCHD_LOADED:-}\" ] || exit 1;;
esac"
  done
}

install() {
  local base="$SERVER/good"
  case "${BASE:-}" in "") ;; *) base="$BASE" ;; esac
  local environment=(env -i HOME="$HOME_DIR" USER=tester PATH="$SHIMS:$TOOLS"
    BRIDGE_PORT="${PORT:-$SERVER_PORT}" BRIDGE_MOVE_PATIENCE=2
    BRIDGE_HEALTH_ATTEMPTS=2 BRIDGE_TAILSCALE="$TMP/no-tailscale" ${ENV_EXTRA:-})
  [ -n "${HOME_STATE:-}" ] || environment+=(BRIDGE_STATE_DIR="$STATE")
  [ "${BASE:-}" = "-" ] || environment+=(BRIDGE_RELEASE_BASE="$base")
  if [ -n "${PIPED:-}" ]; then
    OUT="$(cat "$ROOT/install.sh" | "${environment[@]}" "$BASH_BIN" -s -- "$@" 2>&1)" && RC=0 || RC=$?
  else
    OUT="$("${environment[@]}" "$BASH_BIN" "$ROOT/install.sh" "$@" 2>&1)" && RC=0 || RC=$?
  fi
}

install_staged() {
  local environment=(env -i HOME="$HOME_DIR" USER=tester PATH="$SHIMS:$TOOLS"
    BRIDGE_STATE_DIR="$STATE" BRIDGE_PORT="${PORT:-$SERVER_PORT}" ${ENV_EXTRA:-})
  OUT="$("${environment[@]}" "$BASH_BIN" "$STATE/staging/install.sh" "$@" 2>&1)" && RC=0 || RC=$?
}

json_field() {
  python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); v=d.get(sys.argv[2]); print("" if v is None else v)' "$1" "$2"
}

phase_words() { sed -n 's/.*"phase":"\([a-z]*\)".*/\1/p' "$1" | tr '\n' ' '; }

stat_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }

fresh_home
BASE="" PORT="" ENV_EXTRA="BRIDGE_PASSWORD=sekret123" install --no-service
expect_has "$OUT" "downloading the latest tailscode-server for $PLATFORM" "binary install: says what it is downloading"
check "binary install: succeeds without swift or git" test "$RC" -eq 0
check "binary install: the program lands in the state dir's bin" test -x "$STATE/bin/tailscode-server"
check "binary install: the installed program runs" \
  test "$("$STATE/bin/tailscode-server" --version)" = "tailscode-server 9.9.9"
check "binary install: no checkout is made" test ! -e "$HOME_DIR/.tailscode-server/src" -a ! -e "$STATE/src" -a ! -e "$HOME_DIR/.claude-bridge"
check "binary install: the program is stamped as arriving now, not as built in 2001" \
  test "$(( $(date +%s) - $(stat_mtime "$STATE/bin/tailscode-server") ))" -lt 300
check "binary install: no download leftovers" test -z "$(find "$STATE" -maxdepth 1 -name '.download.*')"
check "binary install: config holds the injected password" \
  grep -Fxq 'export BRIDGE_PASSWORD="sekret123"' "$STATE/config.env"
check "binary install: config holds the port and bind" \
  bash -c "grep -Fxq 'export BRIDGE_PORT=$SERVER_PORT' '$STATE/config.env' && grep -Fxq 'export BRIDGE_BIND=0.0.0.0' '$STATE/config.env'"
check "binary install: config is private" test "$(stat -c %a "$STATE/config.env" 2>/dev/null || stat -f %Lp "$STATE/config.env")" = 600
check "binary install: runner execs the installed program with the state dir" \
  bash -c "grep -Fxq 'exec \"$STATE/bin/tailscode-server\"' '$STATE/run.sh' && grep -Fxq 'export BRIDGE_STATE_DIR=\"$STATE\"' '$STATE/run.sh' && grep -Fq '. \"$STATE/config.env\"' '$STATE/run.sh' && test -x '$STATE/run.sh' && test -f '$STATE/run.sh.sha'"
check "binary install: build stamp names the version and a time the bridge can parse" \
  bash -c "test \"\$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d[\"version\"])' '$STATE/build.json')\" = 9.9.9 && grep -Eq '\"builtAt\":\"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z\"' '$STATE/build.json'"
check "binary install: no phase file outside an update" test ! -e "$STATE/update.state.json"
check "binary install: records that it came from a release, and from where" \
  test "$(json_field "$STATE/install.json" mode)" = release -a "$(json_field "$STATE/install.json" base)" = "$SERVER/good" -a "$(json_field "$STATE/install.json" repo)" = https://github.com/guitaripod/tailscode-server
check "binary install: keeps the installer that came in the archive" \
  bash -c "cmp -s '$STATE/install.sh' '$ROOT/install.sh' && test -x '$STATE/install.sh'"
check "binary install: keeps that installer's checksum beside it" \
  test "$(cut -d' ' -f1 "$STATE/install.sh.sha256")" = "$(sha256sum "$STATE/install.sh" | cut -d' ' -f1)"
check "--no-service: no unit or launch agent is written" test ! -e "$HOME_DIR/.config/systemd" -a ! -e "$HOME_DIR/Library"
check "--no-service: no service manager is called" test ! -s "$SERVICE_LOG"
expect_has "$OUT" "Tailscale: not installed" "pre-flight: reports a missing Tailscale"
expect_has "$OUT" "Claude Code: not installed" "pre-flight: reports a missing Claude Code"
expect_has "$OUT" "Install an agent on this computer: Claude Code" "ending: a computer with no agent is told to install one"
expect_has "$OUT" "opencode (https://opencode.ai) or Oh My Pi" "ending: and every agent the bridge hosts is named"
expect_has "$OUT" "What is left to do" "ending: lists what is left"
expect_has "$OUT" "https://tailscale.com/download" "ending: says where to get Tailscale"
expect_has "$OUT" "$STATE/bin/tailscode-server pair  shows it any time." "ending: says how to get the code once Tailscale is up"
expect_lacks "$OUT" "Waiting for Tailscale" "ending: output that is not a person's terminal is not held waiting"
expect_has "$OUT" "installed but not started" "ending: says it did not start a service"
expect_has "$OUT" "Password  sekret123" "ending: prints the password when the program cannot pair"
expect_has "$OUT" "BRIDGE_PASSWORD=sekret123" "ending: prints the one line the app takes"
expect_lacks "$OUT" "Building from source" "binary install: never mentions a source build"

before_listing="$(cd "$STATE" && find . -type f | sort)"
before_config="$(cksum <"$STATE/config.env")"
before_runner="$(cksum <"$STATE/run.sh")"
before_time="$(stat_mtime "$STATE/bin/tailscode-server")"
sleep 1
BASE="" PORT="" ENV_EXTRA="" install --no-service
check "re-run: succeeds" test "$RC" -eq 0
check "re-run: leaves the same files behind" test "$(cd "$STATE" && find . -type f | sort)" = "$before_listing"
check "re-run: keeps the config" test "$(cksum <"$STATE/config.env")" = "$before_config"
check "re-run: keeps the runner" test "$(cksum <"$STATE/run.sh")" = "$before_runner"
check "re-run: puts the program in place again" test "$(stat_mtime "$STATE/bin/tailscode-server")" -gt "$before_time"
expect_has "$OUT" "Password  sekret123" "re-run: prints the password the config already had"

BASE="" PORT="" ENV_EXTRA="BRIDGE_PASSWORD=other" install --no-service
expect_has "$OUT" "keeping the password already in" "re-run: a different injected password does not rotate the config"
check "re-run: the config still has the first password" grep -Fxq 'export BRIDGE_PASSWORD="sekret123"' "$STATE/config.env"

printf '# my own arrangement\n' >>"$STATE/run.sh"
BASE="" PORT="" ENV_EXTRA="" install --no-service
expect_has "$OUT" "has been edited since this script wrote it" "re-run: an edited runner is left alone"
check "re-run: the edit survives" grep -Fxq '# my own arrangement' "$STATE/run.sh"

touch "$STATE/pair-ok"
BASE="" PORT="" ENV_EXTRA="" install --no-service
expect_has "$OUT" "PAIRING-LINK" "pairing: runs the program's own pair command when it has one"
check "pairing: asks for colour only when the person's terminal can show it" \
  test "$(cat "$STATE/pair-args")" = "pair --color never"
expect_lacks "$OUT" "Password  " "pairing: does not print the password block instead"

fresh_home
recording_service_shims
BASE="" PORT="" ENV_EXTRA="BRIDGE_UNIT=test-bridge.service" install
if [ "$(uname -s)" = Linux ]; then
  check "service: succeeds" test "$RC" -eq 0
  check "service: writes the unit with the runner as its command" \
    grep -Fxq "ExecStart=$STATE/run.sh" "$HOME_DIR/.config/systemd/user/test-bridge.service"
  check "service: enables it and restarts it as a user service" \
    bash -c "grep -Fxq 'systemctl --user daemon-reload' '$SERVICE_LOG' && grep -Fxq 'systemctl --user enable test-bridge.service' '$SERVICE_LOG' && grep -Fxq 'systemctl --user restart test-bridge.service' '$SERVICE_LOG'"
  expect_has "$OUT" "tailscode-server is running." "ending: says running once the bridge answers"
fi

if [ "$(uname -s)" = Linux ] && command -v script >/dev/null 2>&1; then
  fresh_home
  shim systemctl "echo \"systemctl \$*\" >>'$SERVICE_LOG'; exit 0"
  shim loginctl 'exit 0'
  shim claude 'echo "{\"loggedIn\": true}"'
  touch_pair="$STATE/pair-ok"
  LATER="$SHIMS/tailscale-later"
  ( sleep 4
    mkdir -p "$STATE" && touch "$touch_pair"
    printf '#!/bin/sh\ncase "$1" in status) exit 0;; ip) echo 100.64.0.8;; esac\n' >"$LATER.tmp"
    chmod 755 "$LATER.tmp" && mv "$LATER.tmp" "$LATER" ) &
  later_pid=$!
  waiting=(env -i HOME="$HOME_DIR" USER=tester PATH="$SHIMS:$TOOLS" BRIDGE_PORT="$SERVER_PORT"
    BRIDGE_MOVE_PATIENCE=2 BRIDGE_HEALTH_ATTEMPTS=2 BRIDGE_TAILSCALE="$LATER" BRIDGE_TAILNET_WAIT=30 BRIDGE_ASK=0
    BRIDGE_CLAUDE="$SHIMS/claude" BRIDGE_STATE_DIR="$STATE" BRIDGE_RELEASE_BASE="$SERVER/good"
    BRIDGE_UNIT=test-bridge.service "$BASH_BIN" "$ROOT/install.sh")
  OUT="$(script -qec "$(printf '%q ' "${waiting[@]}")" /dev/null 2>&1)" && RC=0 || RC=$?
  wait "$later_pid" 2>/dev/null || true
  check "tailnet wait: the install still succeeds" test "$RC" -eq 0
  expect_has "$OUT" "Waiting for Tailscale on this computer" "tailnet wait: a person's terminal waits for Tailscale"
  expect_has "$OUT" "Tailscale is connected." "tailnet wait: and says when it arrives"
  check "tailnet wait: the server is started again so it lets the person's devices in" \
    test "$(grep -c 'systemctl --user restart test-bridge.service' "$SERVICE_LOG")" -ge 2
  expect_has "$(printf '%s' "$OUT" | sed -n '/^Tailscale is connected\./,$p')" "PAIRING-LINK" \
    "tailnet wait: the code is printed once Tailscale is up"

  fresh_home
  shim systemctl "echo \"systemctl \$*\" >>'$SERVICE_LOG'; exit 0"
  shim loginctl 'exit 0'
  waiting=(env -i HOME="$HOME_DIR" USER=tester PATH="$SHIMS:$TOOLS" BRIDGE_PORT="$SERVER_PORT"
    BRIDGE_MOVE_PATIENCE=2 BRIDGE_HEALTH_ATTEMPTS=2 BRIDGE_TAILSCALE="$TMP/no-tailscale" BRIDGE_TAILNET_WAIT=3 BRIDGE_ASK=0
    BRIDGE_STATE_DIR="$STATE" BRIDGE_RELEASE_BASE="$SERVER/good" BRIDGE_UNIT=test-bridge.service
    "$BASH_BIN" "$ROOT/install.sh")
  OUT="$(script -qec "$(printf '%q ' "${waiting[@]}")" /dev/null 2>&1)" && RC=0 || RC=$?
  check "tailnet wait: giving up still ends the install well" test "$RC" -eq 0
  expect_has "$OUT" "Stopped waiting for Tailscale. Once it is connected, run  $STATE/bin/tailscode-server pair  to show the code." "tailnet wait: and says how to get the code later"
  check "tailnet wait: no restart without Tailscale" \
    test "$(grep -c 'systemctl --user restart test-bridge.service' "$SERVICE_LOG")" -eq 1

  # Answers the offer to put Tailscale on the computer. curl hands out a stand-in for Tailscale's own
  # installer, which leaves a tailscale that is connected only once `up` was run.
  offered() {
    fresh_home
    shim systemctl "echo \"systemctl \$*\" >>'$SERVICE_LOG'; exit 0"
    shim loginctl 'exit 0'
    shim sudo 'exec "$@"'
    OFFER_LOG="$HOME_DIR/offer.log"
    : >"$OFFER_LOG"
    local there="$SHIMS/tailscale-offered"
    rm -f "$there" "$HOME_DIR/up"
    cat >"$HOME_DIR/tailscale-install" <<INSTALL_EOF
echo "installer ran" >>'$OFFER_LOG'
cat >'$there' <<'TAILSCALE_EOF'
#!/bin/sh
echo "tailscale \$*" >>'$OFFER_LOG'
case "\$1" in
  up) touch '$HOME_DIR/up' ;;
  status) [ -f '$HOME_DIR/up' ] || { echo "Logged out."; exit 1; } ;;
  ip) [ -f '$HOME_DIR/up' ] && echo 100.64.0.8 ;;
esac
TAILSCALE_EOF
chmod 755 '$there'
INSTALL_EOF
    shim curl "case \"\$*\" in *tailscale.com/install.sh*) cat '$HOME_DIR/tailscale-install' ;; *) exec '$TOOLS/curl' \"\$@\" ;; esac"
    mkdir -p "$STATE" && touch "$STATE/pair-ok"
    local asking=(env -i HOME="$HOME_DIR" USER=tester PATH="$SHIMS:$TOOLS" BRIDGE_PORT="$SERVER_PORT"
      BRIDGE_MOVE_PATIENCE=2 BRIDGE_HEALTH_ATTEMPTS=2 BRIDGE_TAILSCALE="$there" BRIDGE_TAILNET_WAIT=3
      BRIDGE_STATE_DIR="$STATE" BRIDGE_RELEASE_BASE="$SERVER/good" BRIDGE_UNIT=test-bridge.service
      "$BASH_BIN" "$ROOT/install.sh")
    OUT="$(timeout 60 script -qec "$(printf '%q ' "${asking[@]}")" /dev/null 2>&1 < <(printf '%s\n' "$1"; exec sleep 20 2>/dev/null))" && RC=0 || RC=$?
  }

  offered y
  check "tailscale offer: the install ends well" test "$RC" -eq 0
  expect_has "$OUT" "Install it now with its own installer (https://tailscale.com/install.sh)? [Y/n]" "tailscale offer: asks before anything is fetched"
  check "tailscale offer: a yes runs Tailscale's installer and signs in with a code to scan" \
    bash -c "grep -Fxq 'installer ran' '$OFFER_LOG' && grep -Fxq 'tailscale up --qr' '$OFFER_LOG' || { cat '$OFFER_LOG' >&2; false; }"
  expect_has "$(printf '%s' "$OUT" | sed -n '/^Tailscale is connected\./,$p')" "PAIRING-LINK" \
    "tailscale offer: the phone's code follows without another command"

  offered n
  check "tailscale offer: a no is taken, and nothing is installed" test "$RC" -eq 0 -a ! -s "$OFFER_LOG"
  expect_has "$OUT" "Stopped waiting for Tailscale." "tailscale offer: and the wait goes on as before"

  fresh_home
  shim systemctl 'echo "Failed to connect to bus: No medium found" >&2; exit 1'
  BASE="" PORT="" ENV_EXTRA="BRIDGE_UNIT=test-bridge.service" install
  check "no systemd: the install ends" test "$RC" -ne 0 -a -x "$STATE/bin/tailscode-server"
  expect_has "$OUT" "error: the server is installed, but" "no systemd: in a sentence that says what is there and what is not"
  expect_lacks "$OUT" "No medium found" "no systemd: and not in the words of systemctl"

  # A bare server image: the program's SQLite is missing until the package manager has run.
  # Answers with $1, and the package manager brings the library when $2 is `helps`.
  bare() {
    fresh_home
    local bring=true
    [ "$2" = helps ] && bring="touch '$HOME_DIR/sqlite'"
    shim systemctl 'exit 0'
    shim loginctl 'exit 0'
    shim sudo 'exec "$@"'
    LIBRARY_LOG="$HOME_DIR/library.log"
    : >"$LIBRARY_LOG"
    shim ldd "[ -f '$HOME_DIR/sqlite' ] || echo '	libsqlite3.so.0 => not found'; echo '	libc.so.6 => /lib/libc.so.6 (0x0)'"
    shim apt-get "echo \"apt-get \$*\" >>'$LIBRARY_LOG'; case \"\$1\" in install) $bring ;; esac"
    local asking=(env -i HOME="$HOME_DIR" USER=tester PATH="$SHIMS:$TOOLS" BRIDGE_PORT="$SERVER_PORT"
      BRIDGE_MOVE_PATIENCE=2 BRIDGE_HEALTH_ATTEMPTS=2 BRIDGE_TAILSCALE="$TMP/no-tailscale" BRIDGE_TAILNET_WAIT=1
      BRIDGE_STATE_DIR="$STATE" BRIDGE_RELEASE_BASE="$SERVER/good" BRIDGE_UNIT=test-bridge.service ${3:-}
      "$BASH_BIN" "$ROOT/install.sh")
    OUT="$(timeout 60 script -qec "$(printf '%q ' "${asking[@]}")" /dev/null 2>&1 < <(printf '%s\nn\n' "$1"; exec sleep 20 2>/dev/null))" && RC=0 || RC=$?
  }

  bare y helps
  expect_has "$OUT" "apt-get install -y libsqlite3-0 [Y/n]" "missing library: the line that would run is shown before it is asked for"
  check "missing library: a yes installs it and the prebuilt program goes in" \
    test "$RC" -eq 0 -a -x "$STATE/bin/tailscode-server"
  check "missing library: the list of packages is read first, since a bare image has none" \
    bash -c "head -1 '$LIBRARY_LOG' | grep -Fq 'apt-get update'"
  expect_lacks "$OUT" "Building from source" "missing library: nobody is asked for a compiler"

  bare n helps
  check "missing library: a no installs nothing and ends the install" test "$RC" -ne 0 -a ! -s "$LIBRARY_LOG"
  expect_has "$OUT" "apt-get install -y libsqlite3-0" "missing library: and leaves the line to run"

  bare y fails
  check "missing library: a package manager that did not help ends the install" test "$RC" -ne 0
  expect_lacks "$OUT" "Building from source" "missing library: and still asks nobody for a compiler"

  bare y helps BRIDGE_ASK=0
  check "missing library: with nobody to ask, nothing is run" test "$RC" -ne 0 -a ! -s "$LIBRARY_LOG"
fi

fresh_home
recording_service_shims
BASE="" PORT="$CLOSED_PORT" ENV_EXTRA="BRIDGE_UNIT=test-bridge.service" install
if [ "$(uname -s)" = Linux ]; then
  expect_has "$OUT" "is installed, but it is not answering on port $CLOSED_PORT" "ending: does not claim a bridge that does not answer is running"
  expect_has "$OUT" "journalctl --user -u test-bridge.service" "ending: says where to look"
  expect_lacks "$OUT" "tailscode-server is running." "ending: no false running"
fi

fresh_home
shim tailscale 'case "$1" in status) echo "Logged out."; echo "Log in at: https://login.tailscale.com/a/x"; exit 1;; esac'
shim claude 'echo "{\"loggedIn\": false}"'
BASE="" PORT="" ENV_EXTRA="BRIDGE_CLAUDE=$SHIMS/claude BRIDGE_TAILSCALE=$SHIMS/tailscale" install --no-service
expect_has "$OUT" "Tailscale: installed, but not signed in" "pre-flight: a signed-out Tailscale is named"
expect_has "$OUT" "sudo tailscale up" "pre-flight: and the fix is given"
expect_has "$OUT" "Claude Code: installed, but not signed in" "pre-flight: a signed-out Claude Code is named"
check "pre-flight: the install carries on regardless" test "$RC" -eq 0 -a -x "$STATE/bin/tailscode-server"

fresh_home
shim tailscale 'case "$1" in status) echo "100.64.0.7 box tester linux -"; exit 0;; ip) echo 100.64.0.7;; esac'
shim claude 'echo "{\"loggedIn\": true}"'
BASE="" PORT="" ENV_EXTRA="BRIDGE_CLAUDE=$SHIMS/claude BRIDGE_TAILSCALE=$SHIMS/tailscale" install --no-service
expect_has "$OUT" "Tailscale: connected" "pre-flight: a connected Tailscale is named"
expect_has "$OUT" "Claude Code: installed and signed in" "pre-flight: a signed-in Claude Code is named"
expect_has "$OUT" "Nothing else is left to do" "ending: an empty list says so"
expect_has "$OUT" "http://100.64.0.7:$SERVER_PORT" "ending: the address is the tailnet one"

fresh_home
shim tailscale 'case "$1" in status) echo "100.64.0.7 box tester linux -"; exit 0;; ip) echo 100.64.0.7;; esac'
shim opencode 'echo 2.0.32'
BASE="" PORT="" ENV_EXTRA="BRIDGE_TAILSCALE=$SHIMS/tailscale" install --no-service
expect_has "$OUT" "Claude Code: not installed" "no Claude Code: said plainly"
expect_has "$OUT" "Also on this computer: opencode. Tailscode offers to add what it finds here." "no Claude Code: the agent that is here is named"
expect_lacks "$OUT" "Install an agent on this computer" "no Claude Code: nothing is asked for when another agent is here"
expect_has "$OUT" "Nothing else is left to do" "no Claude Code: the computer is ready"

fresh_home
shim tailscale 'case "$1" in status) echo "100.64.0.7 box tester linux -"; exit 0;; ip) echo 100.64.0.7;; esac'
shim opencode 'echo 2.0.32'
mkdir -p "$HOME_DIR/.bun/bin"
printf '#!/bin/sh\necho 18.18.6\n' >"$HOME_DIR/.bun/bin/omp"
chmod 755 "$HOME_DIR/.bun/bin/omp"
BASE="" PORT="" ENV_EXTRA="BRIDGE_TAILSCALE=$SHIMS/tailscale" install --no-service
expect_has "$OUT" "Also on this computer: opencode and Oh My Pi." "no Claude Code: an agent outside the PATH is found where it installs itself"

fresh_home
BASE="$SERVER/badsum" PORT="" ENV_EXTRA="" install --no-service
check "bad checksum: aborts when there is no way to build" test "$RC" -ne 0
expect_has "$OUT" "Building from source instead, because the download did not match its checksum and was thrown away; that takes 5 to 15 minutes" "bad checksum: one sentence says why and how long"
expect_has "$OUT" "https://www.swift.org/install/" "bad checksum: and how to get Swift"
check "bad checksum: nothing was installed" test ! -e "$STATE/bin/tailscode-server" -a ! -e "$STATE/config.env"

fresh_home
shim git 'if [ "$1" = clone ]; then echo "$*" >>"'"$TMP"'/git.log"; exit 1; fi; exit 0'
shim swift 'exit 0'
rm -f "$TMP/git.log"
BASE="$SERVER/badsum" PORT="" ENV_EXTRA="" install --no-service
check "bad checksum: with a toolchain the source build is what runs" grep -q "clone" "$TMP/git.log"
expect_has "$OUT" "cloning https://github.com/guitaripod/tailscode-server into $HOME_DIR/.tailscode-server/src" "bad checksum: and it clones the repo"

fresh_home
BASE="$SERVER/noasset" PORT="" ENV_EXTRA="" install --no-service
expect_has "$OUT" "because no prebuilt program has been published for $PLATFORM" "missing asset: falls back and says why"

fresh_home
BASE="$SERVER/nothing-here" PORT="" ENV_EXTRA="" install --no-service
expect_has "$OUT" "because no prebuilt release has been published yet" "missing release: falls back and says why"

fresh_home
BASE="http://127.0.0.1:$CLOSED_PORT" PORT="" ENV_EXTRA="" install --no-service
expect_has "$OUT" "because the prebuilt release could not be downloaded" "no network: falls back and says why"

fresh_home
BASE="$SERVER/nostart" PORT="" ENV_EXTRA="" install --no-service
expect_has "$OUT" "because the prebuilt program does not start on this machine" "a program that will not run here: falls back and says why"
check "a program that will not run here: is not installed" test ! -e "$STATE/bin/tailscode-server"

fresh_home
shim uname 'case "$1" in -s) echo Plan9;; -m) echo mips;; *) exec '"$(command -v uname)"' "$@";; esac'
BASE="" PORT="" ENV_EXTRA="" install --no-service
expect_has "$OUT" "because there is no prebuilt program for Plan9 on mips" "unsupported platform: falls back and says why"

fresh_home
BASE="" PORT="" ENV_EXTRA="" install --no-service --from-source
expect_has "$OUT" "Building from source, as you asked; that takes 5 to 15 minutes" "--from-source: says so and how long"
expect_lacks "$OUT" "downloading" "--from-source: downloads nothing"

fresh_home
BASE="" PORT="" ENV_EXTRA="BRIDGE_PASSWORD=sekret123" install --no-service >/dev/null
PHASES="$TMP/phases.log"
rm -f "$PHASES"
real_tar="$(command -v tar)"
real_touch="$(command -v touch)"
shim tar 'cat "'"$STATE"'/update.state.json" >>"'"$PHASES"'"; exec '"$real_tar"' "$@"'
shim touch 'cat "'"$STATE"'/update.state.json" >>"'"$PHASES"'"; exec '"$real_touch"' "$@"'
before_config="$(cksum <"$STATE/config.env")"
before_time="$(stat_mtime "$STATE/bin/tailscode-server")"
sleep 1
BASE="" PORT="" ENV_EXTRA="" install --update --managed
check "managed update: succeeds" test "$RC" -eq 0
check "managed update: says nothing on stdout" test -z "$OUT"
check "managed update: the phases go running, then building" test "$(phase_words "$PHASES")" = "running building "
check "managed update: ends at restarting and leaves the service alone" test "$(json_field "$STATE/update.state.json" phase)" = restarting -a ! -s "$SERVICE_LOG"
check "managed update: the state file has a start time, the installer's pid and the version it found" \
  bash -c "grep -Eq '^\\{\"phase\":\"restarting\",\"startedAt\":\"[0-9T:Z-]+\",\"pid\":[0-9]+,\"target\":\"9.9.9\"\\}\$' '$STATE/update.state.json'"
check "managed update: the log says what happened" bash -c "grep -Fq 'downloading the latest tailscode-server' '$STATE/update.log' && grep -Fq 'installed tailscode-server 9.9.9' '$STATE/update.log'"
check "managed update: the config is untouched" test "$(cksum <"$STATE/config.env")" = "$before_config"
check "managed update: the new program is stamped as newer than the old" test "$(stat_mtime "$STATE/bin/tailscode-server")" -gt "$before_time"

BASE="" PORT="" ENV_EXTRA="" install --update
check "unmanaged update: succeeds and ends at succeeded with a finish time" \
  test "$RC" -eq 0 -a "$(json_field "$STATE/update.state.json" phase)" = succeeded -a -n "$(json_field "$STATE/update.state.json" finishedAt)"

before_binary="$(cksum <"$STATE/bin/tailscode-server")"
before_runner="$(cksum <"$STATE/run.sh")"
BASE="$SERVER/badsum" PORT="" ENV_EXTRA="" install --update --managed
check "failed update: exits non-zero" test "$RC" -ne 0
check "failed update: records failed, and the phase it failed in" \
  test "$(json_field "$STATE/update.state.json" phase)" = failed -a "$(json_field "$STATE/update.state.json" failedIn)" = running -a -n "$(json_field "$STATE/update.state.json" finishedAt)"
check "failed update: the last log line is a sentence for a person" \
  test "$(grep '^error: ' "$STATE/update.log" | tail -1)" = "error: the download did not match its checksum and was thrown away"
check "failed update: the installed program and runner are untouched" \
  test "$(cksum <"$STATE/bin/tailscode-server")" = "$before_binary" -a "$(cksum <"$STATE/run.sh")" = "$before_runner"

fresh_home
BASE="" PORT="" ENV_EXTRA="BRIDGE_PASSWORD=sekret123" install --no-service >/dev/null
mkdir -p "$STATE/staging"
cp "$STATE/install.sh" "$STATE/staging/install.sh"
before_time="$(stat_mtime "$STATE/bin/tailscode-server")"
sleep 1
BASE="-" PORT="" ENV_EXTRA="" install_staged --update --managed
check "update by the kept installer, with no base given: finds the release where the record says" \
  test "$RC" -eq 0 -a "$(json_field "$STATE/update.state.json" phase)" = restarting -a "$(json_field "$STATE/update.state.json" target)" = 9.9.9
check "update by the kept installer: the program is put in place again" test "$(stat_mtime "$STATE/bin/tailscode-server")" -gt "$before_time"
check "update by the kept installer: the record and the installer stay" \
  test "$(json_field "$STATE/install.json" mode)" = release -a "$(json_field "$STATE/install.json" base)" = "$SERVER/good" -a -x "$STATE/install.sh"

printf 'rotted\n' >"$STATE/install.sh"
BASE="$SERVER/bare" PORT="" ENV_EXTRA="" install --update --managed
check "an archive without an installer still updates" test "$RC" -eq 0 -a "$(json_field "$STATE/update.state.json" phase)" = restarting
check "an archive without an installer says so and leaves the kept one alone" \
  bash -c "grep -Fq 'this release carries no installer' '$STATE/update.log' && test \"\$(cat '$STATE/install.sh')\" = rotted"

fresh_home
BASE="" PORT="" ENV_EXTRA="" install --no-service >/dev/null
before_binary="$(cksum <"$STATE/bin/tailscode-server")"
before_installer="$(cksum <"$STATE/install.sh")"
BASE="$SERVER/badscript" PORT="" ENV_EXTRA="" install --update --managed
check "an installer that is not a script is refused before anything is replaced" \
  test "$RC" -ne 0 -a "$(json_field "$STATE/update.state.json" phase)" = failed -a "$(cksum <"$STATE/bin/tailscode-server")" = "$before_binary" -a "$(cksum <"$STATE/install.sh")" = "$before_installer"
check "an installer that is not a script: the reason is a sentence for a person" \
  test "$(grep '^error: ' "$STATE/update.log" | tail -1)" = "error: the installer in this release does not read as a script"

fresh_home
BASE="" PORT="" ENV_EXTRA="" install --no-service >/dev/null
BASE="$SERVER/badsum" PORT="" ENV_EXTRA="" install --update --managed
check "a checksum failure on a release install: the old program, installer and record are as they were" \
  test "$RC" -ne 0 -a "$("$STATE/bin/tailscode-server" --version)" = "tailscode-server 9.9.9" -a "$(json_field "$STATE/install.json" mode)" = release

fresh_home
shim claude 'echo "{\"loggedIn\": true}"'
BASE="" PORT="" ENV_EXTRA="" install --no-service
expect_has "$OUT" "Claude Code: installed and signed in" "claude elsewhere: the one the terminal runs is found"
check "claude elsewhere: the server is told where that is" grep -Fxq "$SHIMS/claude" "$STATE/claude-path"
mv "$SHIMS/claude" "$TMP/claude-of-another-shell"
BASE="" PORT="" ENV_EXTRA="" install --no-service
check "claude elsewhere: a shell that does not have it leaves the note alone" \
  bash -c "test '$RC' -eq 0 && grep -Fxq '$SHIMS/claude' '$STATE/claude-path'"
mv "$TMP/claude-of-another-shell" "$SHIMS/claude"
mkdir -p "$HOME_DIR/.local/bin"
cp "$SHIMS/claude" "$HOME_DIR/.local/bin/claude"
BASE="" PORT="" ENV_EXTRA="" install --no-service
check "claude where it installs itself: no other place is noted any more" test "$RC" -eq 0 -a ! -e "$STATE/claude-path"

fresh_home
shim its-own-node 'echo "{\"loggedIn\": true}"'
shim claude 'exec its-own-node "$@"'
BASE="" PORT="" ENV_EXTRA="" install --no-service
expect_has "$OUT" "Claude Code: installed and signed in" "claude with its node beside it, as npm leaves it: it starts for the service"
mkdir -p "$HOME_DIR/apart"
mv "$SHIMS/claude" "$HOME_DIR/apart/claude"
rm "$STATE/claude-path"
BASE="" PORT="" ENV_EXTRA="BRIDGE_CLAUDE=$HOME_DIR/apart/claude" install --no-service
expect_has "$OUT" "Claude Code: installed, but it starts only from your own terminal" "claude of the terminal alone: it is named as that"
expect_has "$OUT" "run  claude install  once" "claude of the terminal alone: and the way out is given"
check "claude of the terminal alone: the server is not sent there" test "$RC" -eq 0 -a ! -e "$STATE/claude-path"

fresh_home
shim node 'echo "{\"loggedIn\": true}"'
shim claude 'exec node "$@"'
mkdir -p "$HOME_DIR/.local/bin"
printf '#!/bin/sh\nexit 1\n' >"$HOME_DIR/.local/bin/node"
chmod 755 "$HOME_DIR/.local/bin/node"
BASE="" PORT="" ENV_EXTRA="" install --no-service
expect_has "$OUT" "Claude Code: installed and signed in" "claude with its node beside it and an older one the service knows: its own starts it"
rm "$SHIMS/node" "$SHIMS/claude"

fresh_home
mkdir -p "$HOME_DIR/.claude/local"
printf '#!/bin/sh\necho "{\\"loggedIn\\": true}"\n' >"$HOME_DIR/.claude/local/claude"
chmod 755 "$HOME_DIR/.claude/local/claude"
BASE="" PORT="" ENV_EXTRA="" install --no-service
expect_has "$OUT" "Claude Code: installed and signed in" "claude behind the terminal's alias: the place of its old local install is known"

fresh_home
MOVED="$HOME_DIR/it's-\$HOME/claude"
config_folder() { env -u CLAUDE_CONFIG_DIR bash -c '. "$1" && printf %s "${CLAUDE_CONFIG_DIR:-}"' _ "$STATE/config.env"; }
BASE="" PORT="" ENV_EXTRA="CLAUDE_CONFIG_DIR=$MOVED/" install --no-service
check "claude's folder moved: the server is told where its chats and its sign-in are" \
  test "$RC" -eq 0 -a "$(config_folder)" = "$MOVED"
before_config="$(cksum <"$STATE/config.env")"
BASE="" PORT="" ENV_EXTRA="CLAUDE_CONFIG_DIR=$MOVED" install --no-service
check "claude's folder moved: a second run writes nothing twice" test "$RC" -eq 0 -a "$(cksum <"$STATE/config.env")" = "$before_config"
BASE="" PORT="" ENV_EXTRA="CLAUDE_CONFIG_DIR=$HOME_DIR/another" install --no-service
expect_has "$OUT" "this server goes by the Claude Code in $MOVED, and this terminal by the one in $HOME_DIR/another" \
  "claude's folder moved: a terminal with another one is told which the server has"
check "claude's folder moved: and the server keeps its own" test "$RC" -eq 0 -a "$(cksum <"$STATE/config.env")" = "$before_config"

fresh_home
BASE="" PORT="" ENV_EXTRA="CLAUDE_CONFIG_DIR=$HOME_DIR/.claude/" install --no-service
check "claude's folder where it always is: there is nothing to tell" \
  bash -c "test '$RC' -eq 0 && ! grep -q CLAUDE_CONFIG_DIR '$STATE/config.env'"
BASE="" PORT="" ENV_EXTRA="CLAUDE_CONFIG_DIR=some/folder" install --no-service
check "claude's folder named from wherever the shell stands: no service could find it, so it is not told" \
  bash -c "test '$RC' -eq 0 && ! grep -q CLAUDE_CONFIG_DIR '$STATE/config.env'"
mkdir -p "$HOME_DIR/.claude/projects"
BASE="" PORT="" ENV_EXTRA="CLAUDE_CONFIG_DIR=$HOME_DIR/moved" install --no-service
expect_has "$OUT" "add  export CLAUDE_CONFIG_DIR=$HOME_DIR/moved  to $STATE/config.env and run this again" \
  "a server that shows chats already: it is not moved off them, and the way over is given"
check "a server that shows chats already: its config is as it was" \
  bash -c "test '$RC' -eq 0 && ! grep -q CLAUDE_CONFIG_DIR '$STATE/config.env'"
rm -r "$HOME_DIR/.claude"
BASE="" PORT="" ENV_EXTRA="CLAUDE_CONFIG_DIR=$HOME_DIR/moved" install --no-service
check "a server that shows none: the same line run again tells it" test "$RC" -eq 0 -a "$(config_folder)" = "$HOME_DIR/moved"
printf 'export BRIDGE_PASSWORD="kept"\nexport BRIDGE_PORT=%s' "$SERVER_PORT" >"$STATE/config.env"
BASE="" PORT="" ENV_EXTRA="CLAUDE_CONFIG_DIR=$HOME_DIR/moved" install --no-service
check "a config whose last line was never ended: what is added stands on lines of its own" \
  test "$RC" -eq 0 -a "$(config_folder)" = "$HOME_DIR/moved" -a "$(grep -c "^export BRIDGE_PORT=$SERVER_PORT\$" "$STATE/config.env")" = 1

fresh_home
mkdir -p "$STATE/src/.git"
shim git 'case "$1 $2" in "-C "*) shift 2;; esac; case "$1" in status) exit 0;; fetch) exit 1;; esac; exit 0'
shim swift 'exit 0'
BASE="http://127.0.0.1:$CLOSED_PORT" PORT="" ENV_EXTRA="BRIDGE_SRC=$STATE/src" install --update --managed
check "update of a source install stays a source update: no download is tried" \
  bash -c "! grep -Fq downloading '$STATE/update.log' && grep -Fq 'error: could not reach' '$STATE/update.log'"

fresh_home
shim tailscale 'cat >/dev/null; case "$1" in status) exit 0;; ip) echo 100.64.0.9;; esac'
shim claude 'cat >/dev/null; echo "{\"loggedIn\": true}"'
PIPED=1 BASE="" PORT="" ENV_EXTRA="BRIDGE_PASSWORD=sekret123 BRIDGE_CLAUDE=$SHIMS/claude BRIDGE_TAILSCALE=$SHIMS/tailscale" install --no-service
check "piped through bash like the one-liner: tools that read stdin cannot eat the script" test "$RC" -eq 0 -a -x "$STATE/bin/tailscode-server"
expect_has "$OUT" "http://100.64.0.9:$SERVER_PORT BRIDGE_PASSWORD=sekret123" "piped through bash like the one-liner: reaches the ending"

fresh_home
recording_service_shims
HOME_STATE=1 BASE="" PORT="" ENV_EXTRA="" install
OWN="$HOME_DIR/.tailscode-server"
check "a new machine: everything lands under the server's own name" \
  test "$RC" -eq 0 -a -x "$OWN/bin/tailscode-server" -a -f "$OWN/config.env" -a ! -e "$HOME_DIR/.claude-bridge"
check "a new machine: the runner starts the program by its own name" grep -Fxq "exec \"$OWN/bin/tailscode-server\"" "$OWN/run.sh"
check "a new machine: the install record names the project by its own name" \
  test "$(json_field "$OWN/install.json" repo)" = https://github.com/guitaripod/tailscode-server
if [ "$(uname -s)" = Linux ]; then
  check "a new machine: the service carries the server's own name" \
    bash -c "grep -Fxq 'ExecStart=$OWN/run.sh' '$HOME_DIR/.config/systemd/user/tailscode-server.service' && grep -Fxq 'systemctl --user restart tailscode-server.service' '$SERVICE_LOG'"
else
  check "a new machine: the service carries the server's own name" \
    grep -Fq "<string>com.guitaripod.tailscode-server</string>" "$HOME_DIR/Library/LaunchAgents/com.guitaripod.tailscode-server.plist"
  check "a new machine: launchd is told to give the agents every core" \
    test "$(plutil -extract ProcessType raw "$HOME_DIR/Library/LaunchAgents/com.guitaripod.tailscode-server.plist")" = Interactive
  # A plist macOS has already registered is Login Items it announces once; registering the same
  # one again reads as a new background item and raises the notification a second time.
  rm -f "$SERVICE_LOG"
  ENV_EXTRA="LAUNCHD_LOADED=1" HOME_STATE=1 BASE="" PORT="" install
  check "a re-run over a loaded job: the launchd entry is kept, not registered again" \
    bash -c "grep -Fxq 'launchctl kickstart -k gui/$(id -u)/com.guitaripod.tailscode-server' '$SERVICE_LOG' && ! grep -Fq 'launchctl bootstrap' '$SERVICE_LOG'"
  expect_has "$OUT" "keeping the existing com.guitaripod.tailscode-server" "a re-run: the existing service is kept"
fi

# An install the way an installer from before the rename left it: the folder, the program, the
# runner with its checksum, the settings and the service, all under the former name.
former_home() {
  fresh_home
  recording_service_shims
  FORMER_STATE="$HOME_DIR/.claude-bridge"
  OWN="$HOME_DIR/.tailscode-server"
  mkdir -p "$FORMER_STATE/bin"
  printf '#!/bin/sh\necho "claude-bridge 1.0.0"\n' >"$FORMER_STATE/bin/claude-bridge"
  chmod 755 "$FORMER_STATE/bin/claude-bridge"
  printf 'export BRIDGE_PASSWORD="kept"\nexport BRIDGE_PORT=%s\n' "$SERVER_PORT" >"$FORMER_STATE/config.env"
  printf '#!/usr/bin/env bash\nexec "%s/bin/claude-bridge"\n' "$FORMER_STATE" >"$FORMER_STATE/run.sh"
  sha256sum "$FORMER_STATE/run.sh" | cut -d' ' -f1 >"$FORMER_STATE/run.sh.sha"
  if [ "$(uname -s)" = Linux ]; then
    FORMER_SERVICE="$HOME_DIR/.config/systemd/user/claude-bridge.service"
  else
    FORMER_SERVICE="$HOME_DIR/Library/LaunchAgents/com.guitaripod.claude-bridge.plist"
  fi
  mkdir -p "$(dirname "$FORMER_SERVICE")"
  printf 'ExecStart=%s/run.sh\n<key>Label</key><string>com.guitaripod.claude-bridge</string>\n' "$FORMER_STATE" >"$FORMER_SERVICE"
}

former_home
HOME_STATE=1 BASE="" PORT="" ENV_EXTRA="" install
check "over a former install: the folder and the program keep their former names for the server to move" \
  test "$RC" -eq 0 -a ! -e "$OWN" -a "$("$FORMER_STATE/bin/claude-bridge" --version)" = "claude-bridge 9.9.9" -a ! -e "$FORMER_STATE/bin/tailscode-server"
check "over a former install: the password is the one that was there" grep -Fxq 'export BRIDGE_PASSWORD="kept"' "$FORMER_STATE/config.env"
check "over a former install: the runner still starts the program by its former name" \
  grep -Fxq "exec \"$FORMER_STATE/bin/claude-bridge\"" "$FORMER_STATE/run.sh"
check "over a former install: the former service is the one restarted, and no second one is made" \
  bash -c "grep -Eq '(restart claude-bridge.service|bootstrap .*com.guitaripod.claude-bridge.plist)' '$SERVICE_LOG' && ! ls '$HOME_DIR/.config/systemd/user/tailscode-server.service' '$HOME_DIR/Library/LaunchAgents/com.guitaripod.tailscode-server.plist' >/dev/null 2>&1"
expect_lacks "$OUT" "moved this install" "over a former install: no move is claimed when the server made none"
expect_has "$OUT" "Config    $FORMER_STATE/config.env" "over a former install: the ending names where things still are"

former_home
( sleep 3
  mv "$FORMER_STATE" "$OWN" && ln -s "$OWN" "$FORMER_STATE"
  mv "$OWN/bin/claude-bridge" "$OWN/bin/tailscode-server"
  rm -f "$FORMER_SERVICE" ) &
MOVER=$!
HOME_STATE=1 BASE="" PORT="" ENV_EXTRA="BRIDGE_MOVE_PATIENCE=20" install
wait "$MOVER" 2>/dev/null || true
expect_has "$OUT" "moved this install from $FORMER_STATE to $OWN; the old path stays as a link" "a former install the server moves: the move is said"
expect_has "$OUT" "Config    $OWN/config.env" "a former install the server moves: the ending names the new folder"
expect_has "$OUT" "Program   $OWN/bin/tailscode-server" "a former install the server moves: and the program by its own name"

former_home
printf '{"version":"9.9.9","attempts":3,"reason":"the server did not come up under tailscode-server.service"}' >"$FORMER_STATE/move.json"
HOME_STATE=1 BASE="" PORT="" ENV_EXTRA="" install
expect_has "$OUT" "this install keeps its former name, claude-bridge, for now: the server did not come up under tailscode-server.service. It works as before, and the next update tries again." "a move the server gave up: the reason is said and the install is left working"
expect_has "$OUT" "Config    $FORMER_STATE/config.env" "a move the server gave up: the ending names where things still are"

former_home
mv "$FORMER_STATE" "$OWN" && ln -s "$OWN" "$FORMER_STATE"
mv "$OWN/bin/claude-bridge" "$OWN/bin/tailscode-server"
rm -f "$FORMER_SERVICE"
HOME_STATE=1 BASE="" PORT="" ENV_EXTRA="BRIDGE_STATE_DIR=$FORMER_STATE" install --no-service
check "a moved install named by its former path: the link is followed to the server's own folder" \
  test "$RC" -eq 0 -a "$("$OWN/bin/tailscode-server" --version)" = "tailscode-server 9.9.9" -a ! -e "$OWN/bin/claude-bridge" -a -L "$FORMER_STATE"
check "a moved install named by its former path: the runner is written for the new folder" \
  grep -Fxq "exec \"$OWN/bin/tailscode-server\"" "$OWN/run.sh"

fresh_home
BASE="" PORT="" ENV_EXTRA="" install --no-service
printf '#!/usr/bin/env bash\nexport MINE=1\nexec "%s/bin/claude-bridge"\n' "$STATE" >"$STATE/run.sh"
BASE="" PORT="" ENV_EXTRA="" install --no-service
check "a runner somebody edited that starts the former name: the program is put where that runner finds it" \
  test "$RC" -eq 0 -a "$("$STATE/bin/claude-bridge" --version)" = "claude-bridge 9.9.9"
expect_has "$OUT" "keeping $STATE/run.sh" "a runner somebody edited that starts the former name: and the runner is left alone"

# A machine the 1.51.0 installer set up, updating the way its server does it: with the installer it
# kept, from the place it was installed from, into the folder it lives in.
OLD_INSTALLER="$ROOT/scripts/fixtures/install-1.51.0.sh"
OLD_ASSET="claude-bridge-9.9.8-$PLATFORM.tar.gz"
OLD_STAGE="$TMP/old-stage"
mkdir -p "$OLD_STAGE" "$WWW/old"
sed 's/9\.9\.9/9.9.8/' "$FAKE" >"$OLD_STAGE/claude-bridge"
chmod 755 "$OLD_STAGE/claude-bridge"
cp "$OLD_INSTALLER" "$OLD_STAGE/install.sh"
tar -czf "$WWW/old/$OLD_ASSET" -C "$OLD_STAGE" claude-bridge install.sh
printf '%s  %s\n' "$(sha256sum "$WWW/old/$OLD_ASSET" | cut -d' ' -f1)" "$OLD_ASSET" >"$WWW/old/$OLD_ASSET.sha256"
printf '9.9.8\n' >"$WWW/old/latest.txt"

fresh_home
recording_service_shims
FORMER_STATE="$HOME_DIR/.claude-bridge"
OLD_ENV=(env -i HOME="$HOME_DIR" USER=tester PATH="$SHIMS:$TOOLS" BRIDGE_PORT="$SERVER_PORT"
  BRIDGE_HEALTH_ATTEMPTS=2 BRIDGE_TAILSCALE="$TMP/no-tailscale")
OUT="$("${OLD_ENV[@]}" BRIDGE_RELEASE_BASE="$SERVER/old" "$BASH_BIN" "$OLD_INSTALLER" 2>&1)" && RC=0 || RC=$?
check "a 1.51.0 machine: its installer sets it up under the former name" \
  test "$RC" -eq 0 -a "$("$FORMER_STATE/bin/claude-bridge" --version)" = "claude-bridge 9.9.8"
check "a 1.51.0 machine: it keeps the installer it came with" cmp -s "$FORMER_STATE/install.sh" "$OLD_INSTALLER"

OUT="$("${OLD_ENV[@]}" BRIDGE_STATE_DIR="$FORMER_STATE" BRIDGE_RELEASE_BASE="$SERVER/good" "$BASH_BIN" "$FORMER_STATE/install.sh" --update --managed 2>&1)" && RC=0 || RC=$?
check "a 1.51.0 machine updating: its own installer takes the release packed under the former name" \
  bash -c "test '$RC' -eq 0 && grep -Fq 'GET /good/claude-bridge-9.9.9-$PLATFORM.tar.gz HTTP/1.1\" 200' '$TMP/server.log'"
check "a 1.51.0 machine updating: the program it starts is the new one, answering to the former name" \
  test "$("$FORMER_STATE/bin/claude-bridge" --version)" = "claude-bridge 9.9.9"
check "a 1.51.0 machine updating: the installer it keeps from now on is this one" \
  bash -c "cmp -s '$FORMER_STATE/install.sh' '$ROOT/install.sh' && test \"\$(cat '$FORMER_STATE/install.sh.sha256')\" = \"\$(sha256sum '$ROOT/install.sh' | cut -d' ' -f1)\""
check "a 1.51.0 machine updating: the update is left for the server to finish by restarting" \
  test "$(phase_words "$FORMER_STATE/update.state.json")" = "restarting "
check "a 1.51.0 machine updating: nothing is made under the new name by the script" test ! -e "$HOME_DIR/.tailscode-server"

before_time="$(stat_mtime "$FORMER_STATE/bin/claude-bridge")"
sleep 1
OUT="$("${OLD_ENV[@]}" BRIDGE_STATE_DIR="$FORMER_STATE" BRIDGE_RELEASE_BASE="$SERVER/good" "$BASH_BIN" "$FORMER_STATE/install.sh" --update --managed 2>&1)" && RC=0 || RC=$?
check "a machine still under the former name updating with this installer: the program stays where its runner starts it" \
  test "$RC" -eq 0 -a "$("$FORMER_STATE/bin/claude-bridge" --version)" = "claude-bridge 9.9.9" -a "$(stat_mtime "$FORMER_STATE/bin/claude-bridge")" -gt "$before_time" -a ! -e "$FORMER_STATE/bin/tailscode-server" -a ! -e "$HOME_DIR/.tailscode-server"
check "a machine still under the former name updating with this installer: the release under the server's own name is what it takes" \
  grep -Fq "downloading the latest tailscode-server for $PLATFORM" "$FORMER_STATE/update.log"
check "a machine still under the former name updating with this installer: the runner is still the one that starts the former name" \
  grep -Fxq "exec \"$FORMER_STATE/bin/claude-bridge\"" "$FORMER_STATE/run.sh"

printf '\n%s passed, %s failed\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]
