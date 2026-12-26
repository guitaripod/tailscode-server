#!/usr/bin/env bash
# Installs what makes pictures on this machine: ComfyUI at a pinned commit with its own Python, and the
# three files of the Qwen image model, then a service that keeps it running. The server writes this
# script into the folder it is about and runs it as a job of its own, so a server that restarts or
# updates leaves the download alone. Everything stays inside that folder except the one unit file,
# and nothing needs root.
#
# Run again it goes on where it stopped: a whole file is never fetched twice and half a file is
# resumed. What it is doing is one word in `step`, why it stopped is one word in `failure`, and the
# file `installed` says that it ended well. The server counts the bytes itself.
set -Eeuo pipefail

ROOT="${PICTURES_ROOT:?}"
PORT="${PICTURES_PORT:-8188}"
UNIT="${PICTURES_UNIT:?}"
TAILSCALE="${PICTURES_TAILSCALE:-tailscale}"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

UV_VERSION="0.14.0"
UV_SHA256="faea6f7a44be208b108a0356a889cad02491e558920276c8622cf8c9d2caca08"
COMFYUI_COMMIT="b53f77a74e21091cbdebfdf7b85fc80326932646"
MODEL_SITE="https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/a8342359c61979b06a8dafb1a47991fe1f30e994"
MODELS=(
  "diffusion_models/qwen_image_2.1_int8_convrot.safetensors 7256783064 cb74113cb03faecd79611b01fd7fd642f0aa60d6f0b95086abee214d75eaa57d"
  "text_encoders/qwen3vl_8b_int8_convrot.safetensors 9350798360 8bfd0f6e12abf2d2d697ecc888e5e90b0d6741d6708f05799f53afa560452e8f"
  "vae/qwen_image_2.1_vae_bf16.safetensors 675509688 bb21f7473051e1ac368515dd3f2e15cd44d7a11748ee8823e1ddca3e4876b7c9"
)

export UV_CACHE_DIR="$ROOT/cache" UV_PYTHON_INSTALL_DIR="$ROOT/python" UV_NO_CONFIG=1 UV_NO_PROGRESS=1
export UV_HTTP_TIMEOUT=120 PYTHONNOUSERSITE=1

say() { printf '%s %s\n' "$(date +%T)" "$*"; }

# Puts one word where the server reads it, whole or not at all.
note() {
  printf '%s\n' "$2" >"$ROOT/$1.new"
  mv -f "$ROOT/$1.new" "$ROOT/$1"
}

# Stops with a reason. The first one stands: what the other half of the work says once it is told to
# stop is not why it stopped.
fail() {
  say "failed: $1"
  [ -e "$ROOT/failure" ] || note failure "$1"
  exit 1
}

# Whether the disk is what ran out, which every tool words in its own way.
full() { [ "$(df -B1 --output=avail "$ROOT" | tail -n 1)" -lt 200000000 ]; }

stopped() { if full; then fail noDisk; else fail "$1"; fi; }

# Fetches one file, going on from what is there. A connection that drops is tried again for as long as
# each try brings something, and ten tries that bring nothing are the end of it.
fetch() {
  local url="$1" to="$2" idle=0 before after
  mkdir -p "$(dirname "$to")"
  while [ "$idle" -lt 10 ]; do
    before="$(stat -c %s "$to" 2>/dev/null || echo 0)"
    if curl -fsSL --connect-timeout 20 --speed-limit 2000 --speed-time 60 -C - -o "$to" "$url"; then return 0; fi
    if full; then return 1; fi
    after="$(stat -c %s "$to" 2>/dev/null || echo 0)"
    if [ "$after" -gt "$before" ]; then idle=0; else idle=$((idle + 1)); fi
    sleep $((idle < 5 ? 2 : 10))
  done
  return 1
}

matches() { [ "$(sha256sum "$1" | cut -d' ' -f1)" = "$2" ]; }

# One model file: kept once its checksum is right, and one whose bytes are wrong is fetched afresh.
model() {
  local path="$1" size="$2" sum="$3" to="$ROOT/ComfyUI/models/$1" part try
  part="$to.part"
  [ -e "$to" ] && return 0
  for try in 1 2; do
    if [ "$(stat -c %s "$part" 2>/dev/null || echo 0)" -ne "$size" ]; then
      fetch "$MODEL_SITE/$path" "$part" || stopped network
    fi
    if matches "$part" "$sum"; then
      mv -f "$part" "$to"
      say "have $path"
      return 0
    fi
    say "$path did not check out ($try)"
    rm -f "$part"
  done
  fail network
}

models() {
  local line pids=() pid
  for line in "${MODELS[@]}"; do
    # shellcheck disable=SC2086
    model $line &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do wait "$pid" || exit 1; done
}

# uv is one program that brings its own Python, so nothing about this machine's own matters.
tools() {
  [ -x "$ROOT/tools/uv" ] && return 0
  local archive="$ROOT/tools/uv.tar.gz"
  rm -f "$archive"
  fetch "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-x86_64-unknown-linux-musl.tar.gz" "$archive" ||
    stopped network
  matches "$archive" "$UV_SHA256" || fail network
  tar -xzf "$archive" -C "$ROOT/tools" --strip-components=1 || stopped broken
  rm -f "$archive"
}

comfyui() {
  [ -e "$ROOT/ComfyUI/.commit" ] && [ "$(cat "$ROOT/ComfyUI/.commit")" = "$COMFYUI_COMMIT" ] && return 0
  local archive="$ROOT/tools/comfyui.tar.gz"
  rm -f "$archive"
  fetch "https://codeload.github.com/Comfy-Org/ComfyUI/tar.gz/$COMFYUI_COMMIT" "$archive" || stopped network
  mkdir -p "$ROOT/ComfyUI"
  tar -xzf "$archive" -C "$ROOT/ComfyUI" --strip-components=1 || stopped broken
  rm -f "$archive"
  printf '%s\n' "$COMFYUI_COMMIT" >"$ROOT/ComfyUI/.commit"
}

# Python, torch for the driver this machine has, and what ComfyUI asks for, all chosen in one go.
environment() {
  local python="$ROOT/venv/bin/python"
  if [ ! -e "$ROOT/venv/.whole" ]; then
    [ -x "$python" ] || "$ROOT/tools/uv" venv --quiet --managed-python --python 3.13 "$ROOT/venv" || stopped network
    local try
    for try in 1 2 3; do
      if "$ROOT/tools/uv" pip install --quiet --python "$python" --torch-backend=auto \
        torch torchvision torchaudio -r "$ROOT/ComfyUI/requirements.txt"; then
        : >"$ROOT/venv/.whole"
        break
      fi
      full && fail noDisk
      say "the Python packages did not all arrive ($try)"
      sleep 5
    done
    [ -e "$ROOT/venv/.whole" ] || fail network
  fi
  "$python" -c 'import sys, torch; sys.exit(0 if torch.cuda.is_available() else 1)' || fail driver
  rm -rf "$ROOT/cache"
}

program() {
  tools
  comfyui
  environment
}

# What the service runs. ComfyUI has no sign-in, so it answers this machine and its tailnet address and
# nothing else, and it waits for that address rather than start without one. Ten minutes after its last
# picture it is asked to let go of the graphics card, which other programs want too.
write_service() {
  mkdir -p "$UNIT_DIR"
  cat >"$ROOT/start.sh" <<START
#!/usr/bin/env bash
cd "$ROOT/ComfyUI" || exit 1
address=""
while [ -z "\$address" ]; do
  address="\$("$TAILSCALE" ip -4 2>/dev/null | head -n 1)"
  [ -n "\$address" ] || sleep 5
done
let_go() {
  local quiet=0 busy=0 last="" seen=""
  while sleep 60; do
    last="\$(curl -fsS -m 10 "http://127.0.0.1:$PORT/history?max_items=1" 2>/dev/null | cksum)"
    case "\$(curl -fsS -m 10 "http://127.0.0.1:$PORT/queue" 2>/dev/null)" in
      '{"queue_running": [], "queue_pending": []}') quiet=\$((quiet + 1)) ;;
      '') continue ;;
      *) quiet=0 busy=1 ;;
    esac
    if [ "\$last" != "\$seen" ]; then seen="\$last" quiet=0 busy=1; fi
    if [ "\$busy" = 1 ] && [ "\$quiet" -ge 10 ]; then
      curl -fsS -m 10 -H 'Content-Type: application/json' -d '{"unload_models":true,"free_memory":true}' \\
        "http://127.0.0.1:$PORT/free" >/dev/null 2>&1 && busy=0
    fi
  done
}
let_go &
exec "$ROOT/venv/bin/python" main.py --listen "127.0.0.1,\$address" --port "$PORT" \\
  --preview-method auto --disable-auto-launch --disable-partner-nodes
START
  chmod +x "$ROOT/start.sh"
  cat >"$UNIT_DIR/$UNIT.service" <<SERVICE
[Unit]
Description=Pictures for Tailscode (ComfyUI)

[Service]
Environment=PYTHONNOUSERSITE=1
ExecStart="$ROOT/start.sh"
Restart=on-failure
RestartSec=10

[Install]
WantedBy=default.target
SERVICE
}

answers() { curl -fsS -m 5 "http://127.0.0.1:$PORT/system_stats" 2>/dev/null | grep -q comfyui_version; }

# Starts it and waits until it answers, because a program that is installed and does not run is not
# what was asked for.
start_service() {
  local waited=0
  write_service
  systemctl --user daemon-reload || fail service
  systemctl --user enable --quiet "$UNIT.service" || fail service
  systemctl --user restart "$UNIT.service" || fail service
  until answers; do
    waited=$((waited + 2))
    [ "$waited" -lt 300 ] || fail service
    sleep 2
  done
}

main() {
  mkdir -p "$ROOT/tools"
  rm -f "$ROOT/failure" "$ROOT/installed"
  note step download
  local program_job models_job
  program &
  program_job=$!
  models &
  models_job=$!
  trap 'kill $(jobs -p) 2>/dev/null || true' EXIT
  wait -n "$program_job" "$models_job" || stopped broken
  wait "$program_job" || stopped broken
  wait "$models_job" || stopped broken
  note step start
  start_service
  note installed "$(date +%s)"
  note step done
  say "ready on port $PORT"
}

main "$@"
