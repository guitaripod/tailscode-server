# Configuration

Settings live in `~/.tailscode-server/config.env`. Edit it and restart the service. Each one is an
environment variable on a line of its own that starts with `export`, such as
`export BRIDGE_PERMISSION=default`; without the `export` the server never sees it. An empty value falls
back to the default. The names start with `BRIDGE_` because the server was called claude-bridge until
1.52.0, and "the bridge" in these pages is this server.

## The door

[Security](../README.md#security) says what these decide.

| Variable | Default | Meaning |
|---|---|---|
| `BRIDGE_PORT` | `4098` | Listen port |
| `BRIDGE_BIND` | `127.0.0.1` | Bind address. Set `BRIDGE_BIND=0.0.0.0` only when the machine sits behind Tailscale (or an equivalent private overlay) so tailnet clients can reach it |
| `BRIDGE_PASSWORD` | empty | HTTP Basic auth password (username `claude`). One of two keys: a request carrying it is admitted whoever sent it. Required only when the tailnet gate is off or tailscaled is not running, see Security |
| `BRIDGE_TAILNET_AUTH` | `same-user` | Who on the tailnet gets in without a password. `same-user` admits every node signed into the Tailscale account this machine is signed into; a comma-separated list of login names and `tag:` names admits exactly those; `off` disables the gate. Needs the `tailscale` CLI (found automatically; `BRIDGE_TAILSCALE` overrides the path) |
| `BRIDGE_TAILSCALE` | looked for | Path to the `tailscale` binary |
| `BRIDGE_ASK` | `1` | Read by the installer only: `0` keeps it from asking whether to install Tailscale when that is missing |
| `BRIDGE_PERMISSION` | `bypassPermissions` | Claude `--permission-mode`. `bypassPermissions` also passes `--dangerously-skip-permissions` |

## More than one computer

A file that is not on this computer is read from another of yours that has it
([how](protocol.md#files-on-another-computer)).

| Variable | Default | Meaning |
|---|---|---|
| `BRIDGE_FUSION` | `1` | `0` answers from this computer alone |

- **On one Tailscale account** there is nothing to do. The server asks `tailscale` for the computers signed
  in to the account this one is signed in to, and looks for a server at port 4098 and at its own
  `BRIDGE_PORT`. Shared and tagged computers are never asked.
- **Any other two** are linked by hand, once: where one of them has `BRIDGE_TAILNET_AUTH=off`, is on another
  account or on no tailnet, or listens on a port of its own. On the computer that has the files run

  ```sh
  tailscode-server pair --link-only
  ```

  and on the one that should find them

  ```sh
  tailscode-server link '<that link>'
  ```

  Do it the other way round as well for files to be found in both directions. The link may carry a
  password; `tailscode-server link -` reads it from standard input and keeps it out of the shell's history.
  It is kept in `linked-servers.json` beside `BRIDGE_STORE`, readable only by you. `tailscode-server link`
  lists what is linked and `--remove <name>` forgets one. The server need not be restarted.

`GET /fusion` says which servers were found and what to do about one that refuses.

## New chats

| Variable | Default | Meaning |
|---|---|---|
| `BRIDGE_MODEL` | machine's | Default model for new sessions. Unset, it follows `~/.claude/settings.json` (`model`), falling back to `sonnet` |
| `BRIDGE_EFFORT` | machine's | Default reasoning effort. Unset, it follows `~/.claude/settings.json` (`effortLevel`), falling back to `medium` |
| `BRIDGE_WORKDIR` | `~/agentapi-workdir` | Working directory for sessions that didn't choose one (created if missing, also passed as `--add-dir`); a session created with `directory` runs in its own |
| `BRIDGE_CLIENT_NOTE` | `1` | `0` stops appending the short note that tells Claude its replies are read in Tailscode (`--append-system-prompt`, text in `ClientNote.swift`). A conversation keeps the system prompt of its first request until it is compacted, so the switch reaches new chats |

## Finding the agents and their chats

| Variable | Default | Meaning |
|---|---|---|
| `BRIDGE_CLAUDE` | looked for | Path to the `claude` binary. Unset, the server takes the first it finds: `~/.local/bin`, where Claude Code installs itself, the place your terminal ran it from when the installer ran, then where Homebrew, npm (nvm, fnm, mise, asdf and Volta too), pnpm, Bun and Linux packages put it |
| `CLAUDE_CONFIG_DIR` | `~/.claude` | Claude Code's own variable: the folder it keeps its chats, settings, skills and, without a Keychain, its sign-in in. A service reads no shell, so the installer copies it from the terminal it runs in, and every `claude` the server starts goes by it |
| `BRIDGE_PROJECTS` | `projects` in that folder | Claude Code CLI transcript root scanned for discoverable sessions |
| `BRIDGE_BRAINS` | empty | More addresses to look for a local model server at, as base URLs separated by commas |

## Turns and processes

| Variable | Default | Meaning |
|---|---|---|
| `BRIDGE_AUTO_RESUME` | `0` | Resume interrupted turns automatically, machine-wide |
| `BRIDGE_PROCESS_TTL` | `1800` | Seconds an idle conversation's process is kept with nothing running |
| `BRIDGE_PROCESS_POOL` | `4` | Idle processes kept at once; past this the least recently used goes |
| `BRIDGE_LAUNCH_TIMEOUT` | `300` | Seconds a process that has never written a line gets before its launch is called failed |
| `BRIDGE_TURN_SILENCE_TTL` | `7200` | Seconds an open turn may go without a line from its process before it is ended |
| `BRIDGE_STALL_WINDOW` | `600` | Seconds a background shell past its budget must show no CPU and no output before it is ended; `0` leaves it to the person |

## Staying up

[Staying up](recovery.md) says how these work together.

| Variable | Default | Meaning |
|---|---|---|
| `BRIDGE_WORK_MEMORY_HIGH` | 60% of memory | Linux under systemd: memory past which the work the server started is held back, apart from the server itself. With `BRIDGE_WORK_MEMORY_MAX` (80%), `BRIDGE_WORK_SWAP_MAX` (half the high limit) and `BRIDGE_WORK_CPU` (`100`, or `idle`), in [docs/recovery.md](recovery.md) |
| `BRIDGE_RELIEF` | `1` | `0` stops the server ending the one chat that holds the most memory when the machine stalls on it |
| `BRIDGE_PICK_UP` | `60` | Seconds the machine must have been quiet before a chat ended for memory goes on by itself; `0` leaves it to you |
| `BRIDGE_WATCHDOG` | `90` | Seconds the server may go without answering before it ends itself to be started again; `0` leaves it unwatched |

## Pushes

| Variable | Default | Meaning |
|---|---|---|
| `BRIDGE_APNS_KEY` | empty | Path to an APNs `.p8` auth key. Set all four `BRIDGE_APNS_*` values to enable Live Activity and turn-end pushes; leave them empty and the server never pushes |
| `BRIDGE_APNS_KEY_ID` | empty | Key id of that `.p8` |
| `BRIDGE_APNS_TEAM_ID` | empty | Apple developer team id |
| `BRIDGE_APNS_TOPIC` | `com.guitaripod.tailscode.push-type.liveactivity` | Live Activity push topic; set it to your own bundle id + `.push-type.liveactivity` if you ship a different client |

## Predictions

| Variable | Default | Meaning |
|---|---|---|
| `BRIDGE_PREDICTION_BASE` | `http://127.0.0.1:8081/v1` | OpenAI-compatible model server holding the warm prediction model for `POST /sessions/:id/prediction`; a model that is not already loaded is never asked |
| `BRIDGE_PREDICTION_MODEL` | `unrager-4b-gguf` | The prediction model's id on that server (Unrager Live by default, shared with the unrager app) |
| `BRIDGE_PREDICTION_API_KEY` | empty | Bearer token if the prediction server asks for one |
| `BRIDGE_PREDICTION_TIMEOUT` | `8` | Seconds a prediction ask may take before it gives up and the client shows no ghost |

## Files

| Variable | Default | Meaning |
|---|---|---|
| `BRIDGE_STORE` | `~/.tailscode-server/sessions.json` | Session persistence. From 1.19 this file is an index of every conversation without its messages; each conversation's messages live in `conversations/<id>.json` beside it |
| `BRIDGE_STATE_DIR` | `~/.tailscode-server` | Where the running binary's build stamp (`build.json`) is read from; update state always lives in `BRIDGE_STORE`'s directory |
| `BRIDGE_SRC` | `~/.tailscode-server/src` | The checkout self-update operates on (set by the installer's generated runner) |
| `BRIDGE_RELEASE_BASE` | the project's `releases/latest/download` | Installer only: where `latest.txt`, the archives and `CHANGELOG-<version>.md` are served from. A prebuilt install records the one it used in `install.json` and the bridge reads it from there |
| `BRIDGE_BLENDER` | looked for | Path to the `blender` binary that makes 3D models ready to be turned in a chat. Unset, the server looks on the `PATH`, in Applications, and in Snap, Steam and Flathub |

## The installer

Running the install command again updates in place and never overwrites an existing `config.env`.

| Given | It |
|---|---|
| `bash -s -- --from-source` | builds instead of downloading, which it also does where no prebuilt program fits |
| `bash -s -- --no-service` | leaves the service out |
| `BRIDGE_PASSWORD=… bash` | installs with a password a client already chose |

## Without the installer

```sh
git clone https://github.com/guitaripod/tailscode-server
cd tailscode-server
swift build -c release
BRIDGE_PASSWORD=change-me .build/release/tailscode-server

curl -u claude:change-me http://127.0.0.1:4098/status
```

[examples/tailscode-server.service](../examples/tailscode-server.service) is a systemd user unit
(`systemctl --user enable --now tailscode-server`, then `loginctl enable-linger "$USER"` so it runs
without a login session). On macOS use a launch agent with the same environment and `ProcessType`
`Interactive`, without which macOS keeps everything the agents run to a few of the cores.

## The pairing link

`tailscode-server pair` prints `tailscode://connect?v=1&host=…&port=…&agent=claude&name=…[&key=…]`
and a QR code of it. It reads the port and password from the environment, then from `config.env`.

| Option | Prints |
|---|---|
| `--link-only` | just the link, for scripts |
| `--json` | everything, with `redacted` beside `link` |
| `--any-host` | the link and the code even when the computer is not on a tailnet |
| `--color always\|never` | the code in colours or in plain blocks, instead of going by whether it is a terminal |

- **`host`** is this computer's MagicDNS name, else its tailnet IPv4, else IPv6. Off a tailnet it is
  the hostname with a note and no code, because a phone away from this network could not use it, and
  `--link-only` exits 3.
- **`key`** is the password. It is in the link only when nothing else would let the phone in:
  `BRIDGE_TAILNET_AUTH=off`, no `tailscale` CLI, or tailscaled not answering. It is shown only on the
  terminal that asked.
- **`name`** is the hostname without its domain.

## The picture maker

The Image Studio in the apps can set this computer up to make pictures. It takes Linux, an NVIDIA card
with 8 GB or more and about 25 GB of disk, and nothing happens until somebody presses Set Up there. It
installs ComfyUI and the Qwen Image 2.1 model (personal and research use only) and runs them on
127.0.0.1 and this computer's Tailscale address.

| Variable | Default | Meaning |
|---|---|---|
| `BRIDGE_PICTURES_DIR` | `~/.tailscode-server/picture-maker` | Where the picture maker is installed |
| `BRIDGE_PICTURES_PORT` | `8188` | Its port |
| `BRIDGE_PICTURES_UNIT` | `tailscode-pictures` | Its user service |

To take it away:

```sh
systemctl --user disable --now tailscode-pictures
rm -r ~/.tailscode-server/picture-maker ~/.config/systemd/user/tailscode-pictures.service
systemctl --user daemon-reload
```
