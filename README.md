# tailscode-server

The server that [Tailscode](https://github.com/guitaripod/Tailscode) connects to, one per computer. It
runs the coding agents you already have ([Claude Code](https://docs.anthropic.com/en/docs/claude-code),
[OpenCode](https://opencode.ai), [Oh My Pi](https://github.com/can1357/oh-my-pi), Codex, Gemini CLI,
Hermes and any other [ACP](https://agentclientprotocol.com) agent) and serves their chats to your phone,
tablet and other computers over Tailscale. Each agent keeps its own sign-in, so Claude Code runs on your
subscription and the server never asks for an API key. [The agents, one by one](https://midgarcorp.cc/tailscode/agents/)
says how to set each of them up and what it is like from a phone.

```sh
curl -fsSL https://raw.githubusercontent.com/guitaripod/tailscode-server/master/install.sh | bash
```

Or `brew install guitaripod/tap/tailscode-server`.

## What it does

- **Every chat in one list.** Chats started in Tailscode, in a terminal, in OpenCode or in Oh My Pi, each
  continued from any device where it left off.
- **Live turns.** Text, reasoning, tool calls and subagents as they happen, and the pictures an agent
  looked at.
- **One shared queue.** A phone and a desktop can drive the same chat. What you send during a turn waits
  on the server, where any device can edit or cancel it.
- **Goals that take weeks.** A horizon wakes an agent by itself every day or week, measures how far the goal
  is, and reports to you.
- **Work that outlives the app.** Schedules, Live Activities, a push when a turn ends, and a turn the
  computer cut off can be resumed.
- **Chats that work together.** Name a chat in a message and the agent can read it and ask it something,
  on this computer or another of yours. Chats you did not name stay closed.
- **Your computers as one.** A picture, video or file that an agent names opens even when it is on another
  of your computers. Their servers find each other over Tailscale, with nothing to set up.
- **Video for agents that only read pictures.** Send a clip of up to 4 GB and the agent gets its frames,
  with the time on each, and the words said in it.
- **The computer at a glance.** What a chat and the month cost, plan quotas, the git tree, which chat made
  which commit, and search through every transcript. It never changes a repository.
- **Little upkeep.** Sign an agent in or install a new one from your phone. The server updates itself when
  nothing is running and [starts again if it stops answering](docs/recovery.md).

## Requirements

- Linux (x86_64 or aarch64, glibc 2.35 or newer) or macOS 15 or newer on Apple silicon.
- One agent installed and signed in. You can add more from the app.
- [Tailscale](https://tailscale.com) on this computer and on the devices that reach it.
- On Linux, `ffmpeg` if you want to send video.
- [Blender](https://www.blender.org) if you want to see the 3D models your agent makes.

## Install, pair, update

The installer checks the download's SHA-256, makes a password and registers a service that survives a reboot.
If Tailscale is missing it offers to install it, or to open its download page on a Mac. Then open Tailscode on
your phone: the computer shows up there by itself, and there is a QR code to scan if it does not. To do that
part again:

```sh
tailscode-server pair
```

Updates are one press in Tailscode, or automatic if you turn that on there. The server restarts only when
nothing is running, so an update never interrupts a turn. Running the install command again also updates.

Settings are in `~/.tailscode-server/config.env`, and [docs/configuration.md](docs/configuration.md) lists
them all.

## Security

**Anyone who can send this server a message can run commands as you.** By default Claude Code runs with
`bypassPermissions`: shell commands, file changes and network access all happen without asking, because
nobody is at the computer to answer. Treat access to the server as you would treat SSH access.

- **Never put it on the public internet.** No port forwarding, no public reverse proxy, no cloud machine
  with an open firewall. Its password travels over plain HTTP and is not enough on its own. Tailscale is
  what keeps it private.
- **Your own devices need no password.** The server asks Tailscale who is calling and admits devices signed
  in to the same Tailscale account as this computer. Shared devices, guests, tagged servers and anything on
  your local network are refused unless they have the password. `BRIDGE_TAILNET_AUTH` changes who gets in.
- **Your servers read files from each other.** A file that is not on this computer is looked for on your
  others, when you ask with your own devices or the password and never for somebody else you let in.
  `BRIDGE_FUSION=0` turns it off, and
  [docs/configuration.md](docs/configuration.md#more-than-one-computer) has the rest.
- **It will not start unguarded.** With no password, no Tailscale and `bypassPermissions` on, the server
  refuses to run. To run Claude Code under its normal permission rules, put
  `export BRIDGE_PERMISSION=default` in `config.env`: what they allow runs, and the rest is refused.

## Documentation

- [Configuration](docs/configuration.md): every setting, running it by hand, the picture maker
- [Protocol](docs/protocol.md): every route and event, for writing a client.
  [CodingAgentKit](https://github.com/guitaripod/CodingAgentKit) is one in Swift
- [Staying up](docs/recovery.md): memory limits, stalls and the watchdog
- [Updates and releases](docs/updates.md)
- [Changelog](CHANGELOG.md)

## License

GPL-3.0. Copyright (c) 2026 Midgar Oy. See [LICENSE](LICENSE).
