# The protocol

Every route, event and rule tailscode-server answers by. "The bridge" is this server; the settings are in [configuration.md](configuration.md) and the security model is in the [README](../README.md#security).

## Endpoints

All request/response bodies are JSON. Every route (including `/health`) is behind the door:
HTTP Basic auth with username `claude` when `BRIDGE_PASSWORD` is set, and the caller's tailnet
identity when the gate is on — see Security.

| Method | Path | Body | Response |
|---|---|---|---|
| GET | `/health` | — | `ok` |
| GET | `/recovery` | — | How the server is keeping itself answering ([recovery.md](recovery.md)): `apart` (whether it stands in a control group of its own), `limits` (`memoryHigh`, `memoryMax`, `swapMax` in bytes, absent for none; `cpu`), `watchdog` (`state` of `well`, `ailing` or `off`, `detail`, `limit`), `machineStall` and `workStall` (percent of the last ten seconds spent waiting for memory), `work` (each chat's processes: `label`, which is the chat's id, `resident`, `swapped`, `processes`, `abandonedFor`), and `events` (what it ended: `at`, `kind` of `ended`, `abandoned`, `not-ours` or `out-of-memory`, `label`, `bytes`, `processes`, the two stalls). Keys are added to and never renamed |
| GET | `/status` | — | `{"agent": "claude", "model": …, "version": …, "authenticated": bool, "access": {…}, "proto": 2, "epoch": …, "turnWait": 2, "marks": 1, "queue": 1, "tail": 1, "agents": 1, "agentSessions": 1, "permissions": 1, "schedules": 1, "detail": 1, "chapters": 1, "renders": 1, "setup": 1, "claudeInstalled": true}` — `proto`/`epoch` announce the sequenced `/stream` protocol, `turnWait` the protocol version of `/sessions/:id/wait` (`2` holds an `until=settled` wait until the work is over), `marks` that conversations carry `saved`/`pinned`/`archived`/`readAt`, `queue` that this bridge holds the shared queue (see Shared queue), `agents` that it hosts ACP agents (see Other agents), `agentSessions` that it lists the conversations those agents hold themselves to an app that asks (see Other agents), `permissions` that it holds what an agent asks leave for on a card for an app that shows one (see Other agents), `schedules` that it keeps schedules (see Schedules), `detail` that the session read answers the goal, cut-off turn and provider wait whole, `chapters` that it serves a conversation's chapters (see Chapters), `renders` that it holds `/renders/wait`, `tail` that it answers part of a session read (see [Partial session reads](#partial-session-reads)), `access` which door let the request in, and `claudeInstalled` whether Claude Code is on this machine: where it is not, `model` is what the first ready agent runs (`<agent>/<model>`), a chat that names no model starts there, and an app offers none of Claude's models and asks for no sign-in |
| GET | `/stream` | `Last-Event-ID` header or `?since=epoch:seq` | one sequenced SSE stream of everything this bridge knows is happening (below) |
| GET | `/auth` | — | whether the CLI is signed in, as whom, and the sign-in in progress if there is one |
| POST | `/auth/login` | — | starts `claude auth login` on a pseudo-terminal and answers with the URL it printed |
| POST | `/auth/code` | `{code}` | types the code the browser produced; answers with the status once the machine is signed in (`400` with `error` if it wasn't accepted) |
| POST | `/auth/cancel` | — | drops a sign-in that was left waiting |
| GET | `/permissions` | — | the operating-system grants the bridge's agents run under (`platform`, `host`, `executable`, `grants: [{id, state}]`, `requestedAt`); on a Mac, Full Disk Access judged by whether a child can open the privacy database, which never raises a prompt; `grants` is empty on Linux |
| POST | `/permissions/request` | `{id}` | opens System Settings at that grant's list on the Mac and shows the bridge's binary in Finder beside it; answers with the status (`400` for an unknown id or on Linux) |
| GET | `/cores` | — | the machine's processors and where this server's work runs: `platform`, `cpus: [{id, kind: "fast"|"efficient", core}]` (`core` is the lowest thread of its physical core), `canYield` (both kinds present and reachable), `yielding`, `agents` (the processors the server may run on now, whoever set that) and the last `probe` (`at`, `scores: [{id, score}]`, each core's speed alone against the fastest, 1); a Mac answers with no `cpus` and `canYield: false` |
| POST | `/cores/yield` | `{"enabled"?: bool, "lend"?: int}` | moves this server's threads and every process it started onto the efficient cores plus the last `lend` fast physical cores (at most all but one; 0 unless chosen), or back to what it was allowed at start; a thread moves only from where the server last put it, from every core or from the efficient cores, so an affinity someone else chose survives; a program with a line open to the desktop session's own display (`WAYLAND_DISPLAY` and `DISPLAY` of the user manager), and what it started, is never moved and gets every core back when it is found confined; a `systemd-run --scope` an agent made that holds only agents' work is set to `CPUWeight=idle` and moves with the rest; either field alone; kept in `cores.json` and applied again at start before anything is started; answers with `/cores`, which carries `lend` and `fastCores` (fast physical cores it could lend) |
| POST | `/cores/probe` | — | times every core alone (three 25 ms slices of thread time each, best kept), about two seconds; a second asker waits for the one running; answers with `/cores` |
| POST | `/cores/away` | `{"enabled"?: bool, "after"?: seconds, "onLock"?: bool, "holds"?: bool}` | the second switch: while `/cores/yield` is on, agents take every core whenever the desktop says the person is away (the compositor's ext-idle-notify after `after` seconds, snapped to 60, 120, 180, 300, 600, 900, 1200, 1800, 2700, 3600, 5400 or 7200; idle inhibitors such as a film or game count as the person being here unless `holds` is false and the compositor speaks version 2, which hears input alone; or, unless `onLock` is false, a locked screen), and go back to the shared cores the moment they return; each field alone; kept in `cores.json`; answers with `/cores`, whose `away` says `available` (a desktop session answered), `enabled`, `after`, `isAway`, `since`, `onLock`, `holds` and `canIgnoreHolds` |
| GET | `/update` | `?check=false` to skip the remote fetch | `UpdateStatus` — checkout version, the running binary's own stamp, `restartRequired`/`canRestart`, newer commits and their subjects, whether this install can update itself, the `obstacle` in the way named file by file, what the machine is `busy` with, its `automation` policy, the `toolchain` that would build it, an explicit `remote` block, and the phase of the last update |
| POST | `/update` | — | `202 UpdateStatus` once the update is running (`409` when it cannot, with `reason`); poll `GET /update` for `phase`: `running` → `building` → `waiting` → `restarting` → `succeeded`/`failed` |
| POST | `/update/restart` | — | `202 UpdateStatus` — loads a build already on disk, behind the quiet barrier; `409` without a supervisor or with nothing to load |
| POST | `/restart` | — | `202 UpdateStatus` — starts over with or without a build waiting, behind the quiet barrier; `409` without a supervisor or while an update is under way |
| POST | `/restart/now` | — | `202 UpdateStatus` — starts over about half a second after answering, without waiting for quiet, taking over a restart already waiting; the turns it cuts off are picked back up by the start that follows (once in 30 minutes, `chosen-restarts.json`); `409` without a supervisor or while an update is building |
| POST | `/update/auto` | `{enabled}` | `UpdateStatus` — turns unattended updating on or off on this machine |
| GET | `/sessions` | — | `[SessionSummary]`, newest first, store + discovered transcripts merged; one that has stopped at a question says which (`asks`, see [transcript discovery](#transcript-discovery)); `workedSeconds` is how long the agent has worked in it, its turns that are over added together without the time between them or the time a question stood unanswered, and `turnStartedAt` when the open turn began, whose time comes on top (both absent until counted); `workedIn` (`path`, `name`, `others`) is the project a chat with no folder of its own turned out to be about, read from the paths its tool calls touched, with how many others it touched about as much, and `directory` stays where the chat runs; `projectIcon` is the id of that project's icon, or of the folder's |
| GET | `/projects/icon/:id` | — | The icon a `projectIcon` names, a PNG of 96 pixels; an id never changes its picture. 404 for one the server does not hold |
| POST | `/sessions` | `{title?, directory?, model?, effort?}` | the created `Session`; `directory` sets the project directory its turns run in |
| GET | `/sessions/:id` | — | `Session` (404 if unknown), including the turn in flight and, for an agent's conversation, the `permissions` its open turn is waiting on and the `mode` it works in; tagged, so `If-None-Match` gets a `304`, or a `226` with what changed ([partial reads](#partial-session-reads)); `?last=N` answers only the end |
| GET | `/sessions/:id/revision` | — | `{updatedAt, active, turnOpen, background*}` — the session's state in one small answer, for a client polling while its stream is quiet |
| GET | `/sessions/:id/context` | — | what fills the conversation's context window as its own CLI counts it: the system prompt, tools, memory files, skills and agents, the messages split by kind, the buffer held back for auto-compaction, the window and where compaction starts; an agent's conversation answers the agent's own last count instead, as what is used and what is free; `404` when this conversation's window cannot be measured (no transcript yet, or an agent that has not counted) |
| PATCH | `/sessions/:id` | `{title?, saved?, pinned?, archived?, read?: "seen"\|"unread", at?}` | `{"ok": true}` (404 if a title names an unknown session; marks are accepted for any id). `at` is when the person decided: each mark keeps the later decision, not the later arrival |
| DELETE | `/sessions/:id` | — | `{"ok": true}` |
| POST | `/sessions/:id/message` | `{text, model?, effort?, mode?, attachments?}` | `202 {"ok": true, "queued": false}`; the turn runs async, watch `/events`. A prompt sent while this bridge is already running a turn on the session is accepted and **queued** behind it as an item of the shared queue (no transcript echo until it starts) — `202 {"ok": true, "queued": true, "position": n}` — so two clients on one session cannot start two `claude` processes against one transcript. `409` when the session is being written by a turn started outside this bridge (a terminal), which it cannot serialize against |
| POST | `/sessions/:id/permissions/:ask` | `{decision: "once"\|"always"\|"reject"}` | `{"ok": true}`; answers what an agent asked leave for (see Other agents). `400` for a decision that is none of the three, `404` when the conversation is unknown or nothing is asking that any more |
| POST | `/sessions/:id/revert` | `{messageID}` | winds a conversation with an agent that can back to one of the person's own messages (see Other agents) and answers the revert now standing, `{messageID, files: [{path, change: "added"\|"modified"\|"deleted", additions, deletions, patch?}]}`. `409` while a turn holds the conversation, which a client that just pressed Stop asks again; `422` with the reason in `error` for a message that is not the person's, one the agent holds no record of, an agent that cannot, or an agent waiting on an answer; `404` for an unknown conversation |
| DELETE | `/sessions/:id/revert` | — | `{"ok": true}`; undoes the standing revert, and is the same answer when none stands. `409` and `422` as above |
| POST | `/sessions/:id/abort` | — | `{"ok": true, "stopped": bool, "discarded": n, "paused": bool}`; stops the turn in flight and pauses the shared queue behind it, keeping its items (`discarded` is only ever internal continuations now). `409` when there is nothing to stop from here |
| GET | `/sessions/:id/queue` | — | the shared queue: `{"queue": [Item], "paused": bool}` |
| POST | `/sessions/:id/queue` | `{id, text, kind?: "prompt"\|"command", model?, effort?, attachments?}` | `{"started": bool, "queue": [Item], "paused": bool}`. `id` is the client's own UUID and makes the call idempotent. Nothing running: the item starts at once (`started: true`) and never appears in the queue. Otherwise it is appended. Either way the queue stops being paused. `400` for an empty id, an unknown `kind` or an item with neither text nor attachment |
| PATCH | `/sessions/:id/queue/:qid` | `{text?, model?, effort?}` | the snapshot; `409 {"error": "already_started"}` when the item started or is gone |
| DELETE | `/sessions/:id/queue/:qid` | — | the snapshot (also when the id is already gone, so a retry is safe); `409 {"error": "already_started"}` when it has started |
| POST | `/sessions/:id/queue/resume` | — | the snapshot; clears `paused` and starts the head when the session is idle |
| POST | `/sessions/:id/background/stop` | — | `{ended}` — ends the background work the conversation's process is carrying, a hosted agent's jobs too; `409 {error}` names why it would not |
| POST | `/sessions/:id/clear` | — | `{"ok": true}`; drops history and the resumable Claude session id. `409` while a turn is running or queued — fork instead |
| POST | `/sessions/:id/fork` | — | new `Session` (404 if unknown) seeded with the source's history; its first turn runs `--fork-session` so it diverges instead of mutating the parent |
| GET | `/sessions/:id/events` | — | `text/event-stream` of per-session bridge events (below) |
| GET | `/sessions/:id/wait` | — | holds until the turn ends or needs you, then one `TurnWait` JSON object (below); safe for a background URLSession |
| GET | `/sessions/:id/usage` | — | `{costUSD?, tokens?}` for the session's last turn |
| GET | `/sessions/:id/spend` | — | the whole conversation priced turn by turn from the CLI's own transcript — per-turn token tiers (cache write/read split), per-model, always an API-equivalent estimate |
| GET | `/sessions/:id/interruption` | — | the state of a turn the machine cut off, as `{"interruption": Interruption\|null}` — `null` when there is none |
| POST | `/sessions/:id/resume` (also `/sessions/:id/interruption/resume`) | — | `202 {ok, queued, position?, interruption}`; resumes an interrupted turn with a composed continuation brief — what its own transcript says it already did — never a blind re-send. `409 {error, reason, interruption}` when it will not: `reason` is `nothing_interrupted` (`interruption: null`) or `already_resumed` (the record, so the caller can correct its card without asking again); `404 {error, reason: "unknown_session"}` |
| POST | `/sessions/:id/interruption/dismiss` | — | sets the interruption aside; same refusal shape — `409 nothing_interrupted`, `404 unknown_session` |
| POST | `/sessions/:id/auto-resume` | `{enabled}` | resume this session's future interruptions automatically |
| GET | `/sessions/:id/agents` | — | `[SubagentSummary]` — the subagents this session spawned, with what a live one is doing right now (current tool, todo progress) |
| GET | `/sessions/:id/agents/:agentID` | — | `SubagentTranscript` — that subagent's own messages |
| GET | `/search` | `?q=`, `?limit=` | full-transcript search across every session on the machine, subagent sidecars included; honest about what it didn't get to (`truncated`) |
| GET | `/analytics` | `?days=` | the whole machine's usage ledger: every transcript priced turn by turn — totals, per-day series, models, projects, tools, compactions, records |
| GET | `/git` | `?dir=` or `?session=` | `GitSnapshot` — branch, upstream drift, porcelain-v2 status with per-file numstat, recent commits, any merge/rebase left half-done, and whose each change is (`owner`: the chat that wrote it, `ownersTraced`) |
| GET | `/git/diff` | `?path=`, `?staged=`, `?dir=`/`?session=` | `GitPatch` for one file |
| GET | `/git/commit` | `?hash=`, `?dir=`/`?session=` | `GitCommitDetail` via show + numstat |
| GET | `/work` | `?since=`, `?limit=`, `?session=`, `?hash=` | `WorkAnswer` — every commit this machine's conversations made, newest first, each with its conversation, the paths it changed, whether a remote has it and the tag it shipped in; joined from the transcripts' commit commands and the repositories' logs, with nothing written into a repository |
| GET | `/setup` | — | `[SetupReport]` (SetupKit) — what this computer can be made to do. Its one check today is `media.install`, in a report of capability `media`: `ok` with `port` when the ComfyUI it installed answers, `todo` with a fix of kind `job` and its `bytes`, or `blocked` with a `reason` (`system`, `card`, `driver` for an NVIDIA card no driver answers for, `smallCard`, `services`, `tailnet`, `taken`, `noDisk`) and the numbers behind it, with `system`, the Linux it runs by the name in its `os-release` |
| POST | `/setup/fix` | `{"fix": "media.install"}` | the `SetupJob` it started; `409` with the running one, `400` for a fix it does not know, `422` where the computer cannot |
| GET, DELETE | `/setup/jobs/:id` | — | how far the job has come (`step` `download` or `start`, `fraction`, `bytesDone`, `bytesTotal`, `failure` `network`, `noDisk`, `driver`, `service` or `broken`); DELETE stops it and deletes what it downloaded |
| GET | `/commands` | `?directory=` | `[AgentCommand]` — slash commands a headless turn will resolve |
| GET | `/usage` | — | Claude plan rate-limit gauges (session / week / Opus) read from the CLI's own accounting; on a machine that holds no sign-in to read them with, `errorCode` is `no_sign_in` and there are no gauges, and `/usage/grok` answers the same way. A Mac whose sign-in is in the Keychain is such a machine: the server reads `~/.claude/.credentials.json` and never the Keychain. A live window also carries `spentUSD`: what the turns in this machine's own transcripts would have cost at list prices since `spentSince`, where the window opened or was reset early. It is one machine's part of the account's spend, that machine named by `spentBy` in the same words whichever address it is reached by, and absent while the first count is still running and for a window whose start is not known. The account's total over `fraction` is what the whole window is worth. A machine that could not read the plan just now sends `spend` instead, one row a model with `at` (seconds since 1970) and `usd` side by side for the last eight days, for an app to lay over the windows another machine read |
| GET | `/usage/grok` | — | Grok quota gauges, when a Grok key is configured |
| GET | `/usage/opencode` | — | opencode Go subscription usage, read live from opencode's account status with the Go key; the last good reading is marked cached and an unreadable account says why |
| GET | `/files` | `?path=` | `[FileNode]` — directory listing for the project picker |
| GET | `/files/content` | `?path=` | `{path, content}` |
| GET | `/files/raw` | `?path=`, `?tool=`, `?session=` | the file's bytes with its MIME type — what an image part points at; a deleted file falls back to the copy that session's transcript kept for that tool call; one that is on another of the person's computers is read from there (see Files on another computer). Takes one `Range`, and says which bytes the file holds in `X-File-Version`, so a file fetched in pieces is known to be one file |
| POST | `/files/model` | `{path, format?, rev?, again?}` | a 3D model made ready to be turned, by the Blender on this machine: `model` and `still`, each `{url, size, mime}` with a ticket in its `url`, and what is in it. `format` is `usdz` (the default) or `glb`; `rev` names the tool call or message that spoke of the file, so an older answer keeps the model as it stood then; `again` tries one that failed. See [3D models](#3d-models) |
| GET | `/fusion` | — | `{servers: [{name, address, state, by, fix?}]}` — the person's other servers: `state` is `linked`, `away` or `refused`, `by` says whether it was found on the `tailnet` or linked by `link`, and `fix` is what the person does about a refusal. `404` where it is turned off, and `/status` then has no `fusion` |
| POST | `/files/model` | `{path, format?, rev?, again?}` | a 3D model made ready to be turned, by the Blender on this machine: `model` and `still`, each `{url, size, mime}` with a ticket in its `url`, and what is in it. `format` is `usdz` (the default) or `glb`; `rev` names the tool call or message that spoke of the file, so an older answer keeps the model as it stood then; `again` tries one that failed. See [3D models](#3d-models) |
| POST | `/files/downloads/card` | `{token, environment, state, files: [{id, total, received}]}` | `{"ok": true, "delivers": bool}` — the Live Activity of a phone's downloads: while the phone sleeps the server pushes `state` back with `received`, `rate`, `phase` (`running`, `waiting`, `finishing`) and `at` brought up to date on each item named in `files`, counted from the `/files/raw` requests that carry its id in `X-Download-ID` |
| DELETE | `/files/downloads/card` | `?token=` | `{"ok": true}` — the phone writes the card itself again |
| POST | `/uploads` | `{name, mime, size}` | begins a file too large to ride inside a message: `{id, size, chunk, missing}`, `chunk` the bytes in each piece and `missing` the numbers of those still to come. `507` with `reason: "no_room"` when the disk cannot hold it |
| PUT | `/uploads/:id/:chunk` | the bytes of one piece | `{left}`, how many are still missing; pieces may come in any order and several at once, and the same one twice changes nothing |
| GET | `/uploads/:id` | — | the same as `POST /uploads` answered, for a client that lost its connection |
| DELETE | `/uploads/:id` | — | `{"ok": true}` |
| GET | `/attachments/:session/:name` | — | the bytes a prompt carried, served back with its MIME type |
| POST | `/sessions/:id/live-activity` | `LiveActivityRegistration` | registers an ActivityKit push token for this session; `inFront: true` says the app is on screen, where iOS shows no card, so work moving on is pushed every five minutes instead of every 30 seconds until it registers again without it |
| POST | `/push/device` | `{token, environment, rules?, writer?}` | `{"ok": true, "delivers": bool}` — registers a device token for turn-end pushes; `rules` is what this phone wants to hear (`finish`: `settled`, `everyTurn`, `failures` or `never`; `minimumWork`, `needsYou`, `muted`; `quietAtDesk` and `awayAfter` hold its pushes while its person is at a desk), applied per device, and a phone that registered before the rules existed gets `settled`; `writer` (`{address, model, language?}`) names the person's own model, which sums finished work up as `notice.gist` in this device's pushes: asked only at a private address, only while it is in memory, for twenty seconds at most; `delivers` says whether this bridge actually holds an APNs key, so a client can tell a real push from one an older bridge only pretended to accept (requires an authenticated bridge — a password or the tailnet gate) |
| POST | `/push/device/unregister` | `{token}` | forgets it |
| POST | `/presence` | `{desk, name, idle?, locked, leaving, looked}` | a desktop Tailscode's report about the person in front of it: seconds since the last input anywhere on that desktop, whether the screen is locked, whether the app is quitting or the machine sleeping, and the conversations it had on screen with how long ago (`lookedAgo`); for its first 90 s a bridge treats a quiet phone as at a desk, since not every desk has spoken yet; a desk silent for 90 s is gone (requires an authenticated bridge) |
| — | silent push `{"withdraw": [sessionID]}` | — | sent to every device still showing an alert about a chat once it is read (`PATCH` with `read: seen`) or looked at on a desk; the settled Live Activity for it ends too |
| POST | `/push/hold` | `{token, identifier, title, body, sessionID?, threadID?, category?, userInfo?}` | `{"ok": true, "held": bool}` — a notice the phone raised itself while its person is at a desk, sent through APNs once they leave unless a desk had its chat on screen since; `held: false` from a bridge with no push key or a device it does not know |
| GET | `/choices/:shelf` | — | `{key: {value?, at}}` — what a person chose in the app and wears on every device, by the shelf the app files it on (`icons`); `value` is the app's own words and is never read here, absent where the choice was taken back; `at` is milliseconds since 1970 |
| PATCH | `/choices/:shelf` | `{key: {value?, at}}` | folds a device's choices in, the later `at` standing key by key and the greater `value` where two are equal, and answers the whole shelf; a change is told as `machine` with the topic `choices` on `/stream`. 16 shelves of 500 keys, a value up to 4 KB; an entry over a limit is left out |
| GET | `/presence` | — | `{desks: [{desk, name, idle, locked, heard}], looked: {sessionID: date}}` — what is known now, idle counted to this moment |
| GET | `/presence/wait?awayAfter=N` | — | held like `/sessions/:id/wait` (a blank line at once and every 10 s) until no desk is reported, unlocked and used within N seconds, then the same answer with `away: true`; `away: false` at the wait cap, to ask again |
| GET | `/renders/wait?ids=a,b&port=8188` | — | held like `/sessions/:id/wait` (a blank line at once and every 10 s) until none of those jobs is in the line of the ComfyUI on this machine (`127.0.0.1` at that port, never another host), then `{state}`: `ended` once the last of them is over, whatever became of it; `running` at the wait cap, to ask again; `unknown` when the ComfyUI has not answered for a minute. At most 32 ids |

### Partial session reads

A server whose `/status` says `tail: 1` answers part of a conversation two ways.

- **What changed.** A read that sends the tag of the copy it holds in `If-None-Match` and
  `A-IM: tailscode-messages` beside it (RFC 3229) may be answered `226 IM Used`, with
  `IM: tailscode-messages`, the new `ETag`, and a `Session` in which every field but `messages` is
  the whole answer. `messages` are only the ones after `delta.through`. `delta` is
  `{through, rewritten, bytes}`: keep the held messages up to and including the one called
  `through`, put each message of `rewritten` over the held one of the same id, then add `messages`.
  The result is what a full read would have said. `bytes` is what the whole conversation weighs. The
  server remembers the last six answers it gave about a conversation; a tag it no longer knows, or a
  conversation rewritten from its first message, is answered `200` in full. A client that finds
  `through` or a rewritten id missing from its copy drops the copy and reads again without a tag.
- **The end.** `GET /sessions/:id?last=N` answers with the newest messages, at most N (200 at most)
  and about 256 KB, but always back to the person's latest prompt. It carries no tag, no `goal`, and
  stands only until the whole has been read: a message a terminal added to a stored conversation may
  wear another id in it, or be missing when the turn it is in is larger than 8 MB.

An older server ignores both and answers in full.

`Session`: `{id, title, directory?, claudeSessionID?, priorClaudeSessionIDs?, model, effort,
createdAt, updatedAt, messages, lastCostUSD?, lastTokens?, pendingFork?, customTitle?,
autoTitled?, chapters?, chaptersRevision?, goal?, interruption?, autoResume?, agent?,
agentName?, agentSessionID?, scheduleID?, retry?, revert?, canRevert?}` — `chapters` oldest first, each
`{title, turn, messageID?, startedAt, gist?, namedBy}`, with `chaptersRevision` counting every
change so a slow read never undoes a newer list; `retry` is the provider wait an open turn is in.
`Message`: `{id, role: "user"|"assistant"|"system", parts, createdAt}` — `system` carries
transcript boundaries such as compactions.
`Part` is `{kind: "text"|"reasoning", text}`, `{kind: "tool", tool: ToolCall}`,
`{kind: "file", file: FileRef}` or `{kind: "compaction", compaction: Compaction}`.
`ToolCall`: `{id, name, input, output?, status: "running"|"completed"|"error", background?}`.
`background` is `{taskID?, status: "completed"|"failed"|"stopped", summary?, result?, reportedAt?}` —
how work this call handed to the background ended. A Workflow launch or a `run_in_background`
command answers within milliseconds and then runs for minutes, so `status` says only that the
launch worked; the ending arrives later as the harness's own `<task-notification>` line, which the
transcript renders down to one sentence for the reader and which is read here for the two ids and
the returned value that sentence cannot carry. The report is matched to its call by
`<tool-use-id>`, or — for a sweep of orphaned tasks from a dead process, which names no call — by
the task id the launch banner announced. Absent while the work is still out.
Dates are ISO 8601. Sessions persist to `BRIDGE_STORE` across restarts. After a session's first
exchange, a one-shot haiku-model `claude -p` call writes it a 3–6 word title. An agent that names
its own conversation keeps that name: an ACP `session_info_update` title is applied whenever it
arrives, even after the turn closed and the agent is only writing its name now, and DeepSeek
Harness's model-written title is read from its projection cache because its ACP profile exposes no
title surface (the bridge starts it with the harness's all-prompts title provider enabled). A
person's rename pins the title against both.

A `file` part on a **user** message is an attachment that prompt carried; on an **assistant**
message it is a picture the agent looked at — every tool result that hands Claude an image becomes
one, docked at the tool call that read it, with `url` pointing at `/files/raw` so a client renders
the same picture without the base64 the transcript keeps. The picture outlives the file: agents
write screenshots to `/tmp` and clean them up, so `/files/raw` falls back to the transcript's own
copy when the path is gone.

## 3D models

A `.blend`, `.usdz`, `.usd`, `.usda`, `.usdc`, `.glb`, `.gltf`, `.fbx`, `.obj`, `.stl` or `.ply` file an
agent speaks of is shown with `POST /files/model`. The server runs Blender on it once, with no window
and with the scripts inside it switched off, and keeps what comes of it. The file itself is only read.

Beside `model` and `still` the answer carries what the client needs to stand the live model exactly
where Blender's picture has it. Every field is left out when it is not known, and lengths are metres
with Y up:

| Field | What it says |
|---|---|
| `camera` | `{from, at, up, angle}`: where the picture was taken from, `angle` the vertical field of view in degrees |
| `light` | `{lamps, room, film, exposure}`: what lights the scene. A lamp has `at`, `light` (its colour times its strength), `width`, and for a spot `facing` and `cone`; `shadow` marks the one that casts. `room` is the light from all around, `film` Blender's view transform |
| `backdrop`, `clear` | the colour behind the model; `clear` when the scene had no light of its own, so it was lit for the picture and stands on nothing |
| `size`, `middle` | how large the model is in the world, and where its middle stands |
| `parts`, `names` | how many objects it has, and Blender's own name for each by its path in the USDZ, where a name can hold no space or accent. A GLB's nodes carry the names themselves |
| `triangles`, `thinned` | how many triangles there are, and that there were more in the original |
| `seconds`, `moment` | how long its animation is, and the moment the picture shows |
| `whole` | whether every material Blender works out as it renders was painted onto pictures in time |

`422` with a `reason` says why there is nothing to show: `no-blender`, `empty`, `too-slow` or
`unreadable`. Without Blender, a file already in the `format` asked for is answered as it is, with no
`still`.

## Other agents

Besides Claude Code the bridge hosts any agent that speaks the [Agent Client Protocol](https://agentclientprotocol.com) — Hermes, Google Antigravity, DeepSeek Harness, Gemini CLI, Codex, goose, Kimi CLI, Qwen Code, GitHub Copilot and the rest of the [ACP registry](https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json) — on the same port, behind the same door, in the same session list. Nothing else is installed or paired.

- An agent is **found** when its own command is on the machine's PATH (the person's copy, signed in the way they signed it in), **available** when npx or uvx can run it without installing (Hermes through `uvx --from 'hermes-agent[acp]' hermes acp`, DeepSeek Harness, which the registry does not carry, through `npx @deepseek-ai/dsh --profile acp`), **installed** when this bridge downloaded it (a registry archive checked against the registry's sha256, or an agent's own newest GitHub release checked against the digest GitHub publishes for it, unpacked under `~/.tailscode-server/agents/<id>/`), or **custom**. A found agent is listed, never started, until someone adds it. An install belongs to the machine, not to the request that asked for it: a download that outlasts the asking device carries on, and asking again waits for the same one.
- **Antigravity** is Google's CLI running its own ACP server (`agy acp`, from 1.5.0): the `agy` on PATH when there is one and it is new enough (an older copy is passed over), otherwise the CLI's newest release from `google-antigravity/antigravity-cli`, which adding it downloads. It signs in with a Google account through its paste-a-code terminal sign-in, or with a Gemini API key the bridge chooses `gemini-api-key` for; its models carry the thinking levels each one takes; its checklist of steps is the task board, a question it asks is an `AskUserQuestion` card the turn ends on, a command's output is what the command printed, and a request its model refused fails the turn with the service's own message.
- **Ready means it answered.** Adding an agent, and every change to its brain, key or sign-in, opens a real session in it and closes it again (`~/.tailscode-server/agents/probe`); what that proof found is the agent's state until the next one, and an added agent is proved again once a day. A failure is classified from the agent's own words into `needsBrain`, `needsKey` or `needsSignIn`, and kept as `failure` otherwise.
- **A brain.** Hermes with no model of its own is given one the way its own wizard would (`hermes config set model.provider custom`, `model.base_url`, `model.default`): any OpenAI-compatible server on the machine (ollama, llama-swap, LM Studio, vLLM, SGLang on their usual ports, more in `BRIDGE_BRAINS`), or a provider key. A llama-swap that marks agent models (`meta.llamaswap.agent`) offers those alone, by their own names.
- **Keys** are kept one file per agent, `~/.tailscode-server/agents/<id>.env`, mode 0600, handed to the agent as environment variables when it starts and never sent back — a listing says only whether each is set, and `alternative: true` on a key says the agent's own sign-in is the usual way in. A key that answers one of the agent's sign-in methods signs the agent in with it whenever the agent asks, with nobody there.
- **Sign-in** runs the agent's own terminal method (`authMethods` of type `terminal`, which the bridge tells every agent it can run) on a pseudo-terminal, as the agent's usual command with the method's arguments after it, and relays what it prints — lines, links, one-time codes — to whoever asked, and what they type back; a line that is one long link is said as its site, the link itself travelling whole in `links`. An agent-run method is `authenticate` over ACP with its stderr relayed. Exit 0 proves the agent again. An agent a conversation finds signed out reads `needsSignIn` from then on, its models leave `/agents/models`, and the turn says where to sign in.
- **The agent's own conversations.** An agent keeps conversations the bridge never started: every chat somebody had with opencode or Oh My Pi in a terminal or another app. An app that sends `X-Client-Features: agent-sessions` is shown them in `GET /sessions` and on `/stream` beside the bridge's own, each under the id its agent gave it and marked `imported: true`; an app that does not send it sees none of this and is answered exactly as before (the stream writes an `event: skip` frame with the same `seq` in place of a row it leaves out, so nothing reads as a gap). opencode and any other ACP agent that offers `session/list` and `session/load` are asked over ACP (`AcpLibrary`), through one process of the agent that is started while such an app is looking and let go when none is. Oh My Pi is read from the transcripts it writes (`OmpLibrary`, under `~/.omp/agent/sessions` or wherever `PI_CODING_AGENT_DIR` / `PI_CONFIG_DIR` put them), because its ACP replay signs a transcript every time one is opened, names each message afresh on every reading, dates nothing and leaves out what was said before a compaction: read from the file, a chat keeps its own message ids, times, models, costs and compaction seams, is dated by when it last moved and never by the file's date, is named by what was first said in it, and a conversation Oh My Pi moved to a new file is one chat under the id it was first known by. Each is listed with the model and the thinking level it runs on: opencode's from its own session list (`GET /api/session`, the reading that also finds subagents), Oh My Pi's from its transcript's `model_change` and `thinking_level_change` rows, and any other agent's from the first time the chat is opened. Opening such a chat reads its history; sending into it picks the agent's own session back up, so the terminal and the app carry on one conversation; a turn somebody took elsewhere is added to the bridge's copy the next time the chat is read; a fork branches the agent's own session where the agent can (`session/fork`); and deleting deletes the agent's copy where the agent can (`session/delete`) and hides it here where it cannot. A chat an ACP agent left unnamed is named by what was first said in it once it has been opened (`agent-titles.json`).
- **Oh My Pi** is hosted as its own ACP server (`omp acp`) when `omp` is on the machine's PATH.
- **Checking an agent by hand.** `scripts/acp-probe.py steps.json -- <agent command>` drives any ACP agent through scripted requests and prints every line it says, which is how an agent's real shapes were read before the translator was written for them. `scripts/fake-gemini.py <port> <log dir> [script.json]` is a scripted stand-in for the Gemini API: Antigravity with a scratch `HOME`, any `GEMINI_API_KEY` and `GOOGLE_GEMINI_BASE_URL` pointed at it runs whole turns (tools, questions, refusals) with no Google account, and every request it made is kept to read.
- **A conversation with an agent** is bound by its first turn that names one of the agent's models (`<agent id>/<model id>`, the agent's default being `<agent id>/default`) and keeps that agent: a turn naming another answers in the conversation that it has to be carried. One agent process per conversation, kept between turns and reaped when idle like Claude's; a later process picks the agent's own session back up (`session/resume`, else `session/load` with the replay swallowed), and an agent that can do neither starts again with a brief of the conversation the bridge holds. The agent's updates are translated into the stream-json Claude Code writes, so the same assembler, journal, queue, live mirror, wait route, Live Activity and push carry them: `execute` becomes Bash, `read` Read, `edit` Edit or Write, `search` Grep or WebSearch, `fetch` WebFetch, a call of no kind titled with a Claude tool's name (`bash`, `write`, `todo_write`, as DeepSeek Harness sends every call) that tool, the agent's plan a `TodoWrite`, `session_info_update` the title. A call's input that arrives after the call was announced is added to its card. What a subagent says and does stays out of its parent's answer: the `Agent` call stands for it. Fork answers 409 for an agent conversation.
- **What an agent asks of the person.** A form the agent puts to the person mid-turn (`elicitation/create`, which the bridge tells every agent it can show) is an `AskUserQuestion` card the turn ends on, exactly as a Claude question does: the conversation goes idle, the push and the Live Activity say a question is waiting, and the agent stays inside its own prompt. The person's next message is the answer. A client answers a card with one line for each question, `Answering "<question>": <picked>, <picked>`, and plain words answer a form that asks one thing; the bridge reads that into the form's fields (a choice, several, a yes or no, a number, words of the person's own, the own-words field beside a choice), marks the message `answers: <call id>`, records the answer on the card and lets the same prompt carry on into a new assistant message. A message that is no answer dismisses the form and is then sent as a prompt of its own. Leave an agent asks for (`session/request_permission`) is held as a card only when both sides can carry it: the app that sent the turn declared `X-Client-Features: permissions`, and the agent asks sparingly (opencode, whose own rules decide what needs asking). It arrives as the `permissions` event and on the session read, a push of category `tailscode.permission` goes to the devices that hear asks, and `POST /sessions/:id/permissions/:ask` answers it with `once`, `always` or `reject` (an agent that offers no standing yes is given this once). Every other pairing is given leave at once, `allow_once` first, as Claude runs with full permissions here: an app that shows no card must not leave a turn waiting forever, and Oh My Pi's ACP mode asks before every command.
- **Usage and compaction.** What an agent says of its session (`usage_update`) is the conversation's: how full the window is becomes `lastTokens` and the answer of `GET /sessions/:id/context`, and what the session has cost so far `lastCostUSD`, whether the agent says it during the turn or after it. A compaction an agent announces (opencode's `compaction_update`, which the bridge asks for by saying it follows compactions, or its `opencode/compaction` marker; Oh My Pi's `_omp/compaction/start` and `/end`) is the `compaction` event and the seam a Claude compaction gets, with the agent's summary and the numbers it gave.
- **Winding a conversation back.** ACP has no word for undoing a turn, so an agent that keeps snapshots of the files it changes is asked in its own way, named by its recipe (`AgentRecipe.rewinds`) and reached through one seam (`AgentRewinder`). opencode is the one such agent today: `OpencodeAPI` runs `opencode api --standalone` for each question, a short-lived process against the same store the conversation's ACP process reads, which honours a revert staged this way. `GET /sessions/:id` says `canRevert: true` for a conversation whose agent can (asked of each copy of the agent once, so an opencode too old for the command says nothing), and carries the standing `revert`. A revert names one of the person's messages by the id this bridge serves; the agent's own id for it is the same id for a conversation read from the agent, and otherwise is found by when the message was said and what it said (`AgentPromptMatch`), and a message that never reached the agent (an answer to a question card, a turn refused before it began) is refused as a revert point. The messages set aside stay in `messages` until the person's next message, which drops them here (`revertCommitted`) in the same breath as the agent drops them on being prompted; chapters that began in what was cut go with it. A message sent while the agent is still answering a revert waits in the shared queue. A revert settled in the agent's own terminal is followed the next time the agent's copy is seen to have moved: gone from the agent with the message still held is an undo, gone with the message is final.
- **An agent's subagents.** opencode gives every subagent a session of its own and lists it over ACP beside the person's conversations, with nothing in the listing that says which is which. An agent that can tell them apart lends that through one seam (`AgentFamily`, for opencode `OpencodeAPI` reading `GET /api/session`, where a child names its `parentID`): the bridge asks once for each whole pass over an agent's conversations, and again when a page holds an id it has not placed, keeps a child off the list, and serves it under the conversation that started it as `GET /sessions/:id/agents` and `GET /sessions/:id/agents/:agentID`, the routes a Claude Code subagent answers on. A child counts as at work while its conversation's turn runs and it moved in the last half minute. A child opencode's workflow tool started carries `metadata.workflow` (`run`, `call`, `label`): it is served with `runID` as the run, `toolUseID` as the workflow call that started it, its label as its title and `agentType` `workflow-subagent`, which is how a client seats it on that call's card. While such a call runs, the steps opencode reports from its children over ACP (`_meta["opencode/child-session"]`) are never the answer; each child's newest step is one line of the running call's `output` (`<label>: <step>`, the child that moved last on the last line, at most 12), sent as a `tool` event, and the call's own result replaces it when it ends.
- **Names.** A title set with `PATCH /sessions/:id` stands here whatever the agent says. Where the agent names its own conversations (`AgentTitler`, opencode today) it is written there too, once and without waiting on the answer, after the running turn when there is one. Every title change — a person's, the bridge's, an ACP agent's, or DeepSeek Harness's own — lands through the same store path, so list rows, chapter names, the Live Activity card and the titles agent naming reads back agree.
- **What omp-bridge knew.** omp-bridge is the server that hosted Oh My Pi before this bridge did. It listed a transcript under an id of its own once somebody opened it, had a model name it, kept the person's marks for it and remembered the chats they deleted, and none of that is in Oh My Pi's transcripts. Where its state is on the machine (`~/.omp-bridge`, or `OMP_STATE_DIR`), `OmpLibrary` reads it (`OmpBridgeLedger`, read only, again whenever omp-bridge writes it) and takes it over into the ids the conversations go by here, which stay the ids Oh My Pi gave them (`OmpTakeover`, kept in `agents/omp-takeover.json`, so it outlives omp-bridge and its files): a conversation is called what a person named it there, else what Oh My Pi named the session, else what omp-bridge's model named it, else what was first said in it; a chat deleted there is not listed, and one omp-bridge still lists is, whatever its list of deleted ones says; the marks are folded into this bridge's own, each mark going to its later decision, so both servers can run side by side while a device still talks to the old one. `GET /agents/:id/former-ids` answers `{"<omp-bridge's id>": "<the conversation's id here>"}` for an app that kept something of its own under the old id, and `{}` for an agent no earlier server hosted.
- **The servers it took over from.** `opencode serve` as Tailscode's installer set it up, and omp-bridge, are known by the names of their services (`FormerServer`: systemd user units and launch agents). Once a device has moved an agent's chats here it asks for the old server to be turned off, and the bridge stops the services and keeps them from starting (`systemctl --user disable --now`, `launchctl disable` then `bootout`), what restarts the server first, removing no file. Stopping a server ends the turn it is running, so it is asked first (`FormerServerPulse`: omp-bridge's `GET /update` says whether its machine is quiet, opencode 2's `GET /api/session/active` lists every session in flight, opencode 1 is asked `GET /session/status` for each project it knows), at the port and with the password its own settings file names. A busy server is left up and asked again every twenty seconds until it is quiet (`FormerServerRetirement`); what waits is kept in `former-servers.json` beside the sessions, so a restart carries on, and is let go after a week. A server that does not answer or cannot be read counts as quiet. An opencode service is touched only when its file mentions Tailscode (the installer's marker, or the description of a unit written by hand from the app's earlier instructions); any other is its owner's. A device that reached the machine through one of those servers and does not hold this bridge's password may ask for it with the old server's own (`FormerPairing`, the one route the door lets through unsigned): that password opened a shell here already. Status says `formerServers: 1`.
- **Modes and commands.** The ways of working an agent offers a session (opencode's `build` and `plan`, Oh My Pi's `default` and `plan`) are read when the agent is proved and listed on its row as `modes` and `currentMode`. A message that names one (`mode`) moves the conversation to it from that message on, queued ones included; a mode the agent moves to itself (a plan approved) is recorded on the session; a mode the agent does not offer changes nothing. The slash commands an agent says it takes (`available_commands_update`) are kept from its newest session, and from its proof before any conversation, and listed by `GET /agents/:id/commands` in the shape `/commands` has, with `source: "agent"` and the agent's name as `scope`. A command is run by sending it as the message.

| Method | Path | Body | Response |
|---|---|---|---|
| GET | `/agents` | `?refresh=1` re-asks the local model servers | `{agents: [{id, name, version, description, icon, website, source, added, state, runtime, failure, models, currentModel, efforts, modes, currentMode, keys: [{env, name, url, set, alternative}], signIn: [{id, name, description, kind}], brain, brainStyle, distribution, checkedAt}], brains: [{id, name, baseURL, models: [{id, name}]}]}` |
| GET | `/agents/registry` | — | the ACP registry as this machine can run it: `[{id, name, version, description, icon, authors, website, distribution, installable, runtime, here}]` |
| GET | `/agents/:id/commands` | — | the slash commands the agent takes: `[AgentCommand]` with `source: "agent"` |
| GET | `/agents/:id/former-ids` | — | which conversation each id an earlier server listed for this agent is: `{"<old id>": "<id here>"}` |
| GET | `/former-servers` | — | what the services of the servers this bridge took over from are doing on the machine: `[{agent, state}]`, `state` one of `running`, `busy` (asked to go and in the middle of a turn), `off`, `absent`, `kept` (a service of that name nothing says was set up for Tailscode) |
| POST | `/former-servers/:agent/retire` | — | stops that server's service and keeps it from starting, deleting nothing: `{agent, state}`. A server in the middle of a turn answers `busy` and is turned off by the bridge once quiet; `409` while this bridge does not host the agent ready, `404` for an agent with no former server |
| POST | `/pairing/call` | — | introduces this computer to the phones and tablets on its own Tailscale account, which is what `pair` asks for: `202` `{calling: true}`, or `409` where a device could only get in with the password. For an hour, every three seconds in the first fifteen minutes and once a minute after that, the server connects to port 4180 of each one that is online and sends one line, its `tailscode://connect` link without a key; a phone whose setup screen is open answers `taken` or `busy` and both hang up. The phone believes a caller only about itself: a link that names another address is turned into one to the address the call came from (`PairingCall` in PairingKit) |
| POST | `/pairing/former` | `{agent, password}` | asked without signing in: `{key}`, this bridge's password, for the password the agent's former server was installed with on this machine; `403` refused, `429` after five wrong tries in ten minutes, `404` when this bridge has no password |
| GET | `/agents/models` | — | every ready agent's models: `[{id, name, provider, providerName, agent: true, variants}]` |
| POST | `/agents/install` | `{id}` | downloads, checks and unpacks an agent (or readies an npx/uvx one), adds and proves it; `422` with `error` when the runtime is missing, the release could not be read or the checksum does not match |
| POST | `/agents/:id/add` · `/remove` · `/check` | — | adds and proves (downloading first an agent that is on the machine in no other way) · forgets · proves again |
| POST | `/agents/:id/key` | `{env, value}` | keeps a key and proves the agent |
| POST | `/agents/:id/brain` | `{kind: "local", brain, model}` or `{kind: "key", provider, key}` | gives the agent a model to think with and proves it |
| POST | `/agents/:id/signin` | `{method}` | starts the agent's sign-in; `GET` reads `{state, lines, links, codes, exitCode}`, `/signin/input` `{text}` types into it, `/signin/cancel` ends it |

`/stream` carries a `machine` frame (`{"topic": "agents"}` or `"schedules"`) whenever either changes.

## Schedules

The machine keeps the clock: a schedule lives here, in `~/.tailscode-server/schedules.json`, and asks whether or not any app is open. Rules are the ones people say — `{"kind": "once", "at"}`, `{"kind": "daily", "hour", "minute"}`, `"weekdays"`, `{"kind": "weekly", "weekday" (1 = Sunday), …}`, `{"kind": "hours", "every", "hour", "minute"}` — read in the `timeZone` of the device that made it. A due schedule is sent through the store's own road (so it queues behind a live turn rather than racing it) into its one conversation (`thread: "continue"`, the default) or a new one (`"fresh"`), with its model and level, an ACP agent's included. With `quiet` on (the default for a repeat) a run after the first is told, in what the agent is handed and never in the stored message, to answer exactly `NOTHING NEW` when nothing changed; such a run's answer becomes "Nothing new since the last check.", the conversation is marked read on this machine's clock and nothing is pushed. A failure always speaks. A machine that was off asks once for what it owed if the latest missed time is within 12 hours (`caughtUp`, with `missed` counting the times it slept through) and otherwise records `missed` with `failure: "off"`; a run still going when the next is due records that one `missed` with `failure: "busy"`. At most 50 schedules; a one-off that ran is kept three days.

| Method | Path | Body | Response |
|---|---|---|---|
| GET | `/schedules` | — | `[{id, text, title, model, effort, directory, rule, timeZone, next, paused, thread, quiet, sessionID, createdAt, createdBy, runs: [{id, scheduledFor, startedAt, endedAt, sessionID, outcome, ending, missed, failure}]}]`, soonest first; `outcome` is `running`, `answered`, `quiet`, `failed`, `missed` or `caughtUp` (how a caught-up run ended is `ending`) |
| POST | `/schedules` | `{text, rule, timeZone, model?, effort?, directory?, title?, thread?, quiet?, sessionID?, createdBy?}` | `201` with the schedule; `422` with `error` for a time already gone, an unreadable rule or a full machine |
| GET · PATCH · DELETE | `/schedules/:id` | `PATCH`: any of `text, title, model, effort, rule, timeZone, paused, thread, quiet` | the schedule · the changed schedule · `{ok}` (its conversations stay) |
| POST | `/schedules/:id/run` | — | asks now; a repeat keeps its hour |

A conversation a schedule made carries `scheduleID` and is `scheduled: true` in a listing.

## Horizons

A horizon is a goal that takes weeks: what it should come to, the number that shows how far it is, by when, how often a round wakes, and the rules for what a round may do alone. Each lives in `~/.tailscode-server/horizons/<id>/`: `horizon.json`, `readings.json`, `rounds.json` and `notebook.md`, the one file the rounds themselves write. `GET /status` reports `horizons: 1`, and `/stream` carries `{"topic": "horizons"}` whenever one changes.

- **A round is a fresh conversation** with its brief in what the agent is handed and never in the stored message: the goal, the measure and its latest readings, the rules, what the person said and answered since, the open questions, the eight rounds before, the notebook, and the form of the report. It carries `horizonID` (`horizon` in a listing), names itself `Round N · <name>`, and raises no push and no Live Activity of its own until the person speaks in it.
- **A report is the last lines of the round's answer**: `Headline:`, `Did:`, `Learned:`, `Next:`, `Ask: question | choice | choice`, `Withdraw: q2`, `Reached: yes`. A headline of `NOTHING NEW` is a quiet round. An answer without a report ends the round once its conversation has been still for 15 seconds, with the answer's first line as its headline.
- **The measure** is a command run by the login shell in the horizon's folder; its number is the last one printed, or the first group of `pattern`. It is read before every round, after one that reported something, and once a day at the horizon's hour. One reading stands for a day.
- **What wakes a round** (`cause`): `clock`, `person`, `answer` (the last open question was answered, 45 seconds later so an answer can be changed), `target` (the number met the target; once a week at most) and `date` (`by` has come; the last round). A machine that was off catches up once.
- **States**: `active`, `paused` (by the person, or after four failed rounds in a row), `reached` (a round said `Reached: yes`) and `ended` (after the round `date` woke). Waking one that is not active makes it active.

| Method | Path | Body | Response |
|---|---|---|---|
| GET | `/horizons` | — | `[{id, name, hue, goal, charter, directory, model, effort, measure: {command, label, unit, pattern, directory, lowerIsBetter, timeout}, start, target, by, rule, timeZone, state, stateAt, next, asks: [{id, round, text, choices, askedAt, answer, answeredAt, readIn}], notes, measureFailure, measuring, readings: [{at, value}], rounds, roundCount, running, notebookPath, notebookAt, createdAt, updatedAt}]`, oldest first; `rounds` holds the latest twelve, newest first: `{number, cause, startedAt, endedAt, sessionID, outcome, headline, did, learned, next, value, failure}` with `outcome` `running`, `reported`, `quiet` or `failed` |
| POST | `/horizons` | `{goal, name?, hue?, charter?, directory?, model?, effort?, measure?, start?, target?, by?, rule?, timeZone?, readings?, notebook?, wake?}` | `201` with the horizon; its first round begins at once unless `wake` is false; `422` with `error` for what cannot be kept |
| POST | `/horizons/draft` | `{text, directory?, timeZone?}` | a draft made from a sentence by Claude Code reading the folder; nothing is saved |
| POST | `/horizons/measure` | `{measure, directory?}` | tries a measure: `{value, failure, output, seconds}` |
| GET · PATCH · DELETE | `/horizons/:id` | `PATCH`: any field of a draft but `start`, `readings`, `notebook` and `wake`, and `state`, `clear: ["measure" \| "target" \| "by" \| "readings"]` | the horizon · the changed horizon · `{ok}` (its conversations stay) |
| GET | `/horizons/:id/rounds` · `/horizons/:id/notebook` | — | every round kept (500) · `{path, text, updatedAt}` |
| POST | `/horizons/:id/wake` · `/horizons/:id/measure` | — | begins a round now (`409` while one is at work) · reads the number now |
| POST · DELETE | `/horizons/:id/notes` · `/horizons/:id/notes/:note` | `{text, wake?}` | a word to the next round · takes back one that no round has read |
| POST | `/horizons/:id/asks/:ask` | `{answer, wake?}` | answers a question; `422` once a round has gone on with the answer |

## Chapters

A title says what a conversation is about now, not how it got there, so the bridge also keeps its
stretches. Every third of the person's messages the bridge's one-shot titler looks at whether the
name still fits and answers `KEEP`, `RENAME: …` for the same work reworded, or `MOVED n: …` where a
new topic began. A move renames the conversation, opens a chapter at the message named and sums up
the chapter it closed in one past-tense sentence; a person's own rename pins the title while the
chapters still follow the topic underneath it. A failed look is asked again at the next message
instead of read as `KEEP`, and an ACP agent that names its own conversation is left alone.

A conversation older than chapters and six or more of the person's messages long is split once, the
first time it is read: its messages are numbered and the titler answers one `n | title | what it
came to` line per chapter, with a split that opens a chapter at nearly every message refused and
one finer than a chapter per three messages folded to that.

`Session.chapters` is the list oldest first — `{title, turn, messageID?, startedAt, gist?,
namedBy}` where `namedBy` is `prompt`, `model`, `person`, `agent`, `schedule`, `fork` or `kept` —
and `chaptersRevision` counts every change. The stream carries a `chapters` frame whenever they
change, and a fork carries the chapters it was cut from. `GET /status` reports `chapters: 1`.

## Signing in

A signed-out CLI does not fail a turn — it answers it, with "Not logged in · Please run /login" —
so the bridge reports the machine's account state (`/status` carries `authenticated`, `/auth` the
detail) and can run the sign-in itself. `claude auth login` is a terminal program that prints an
OAuth URL and waits for the code the browser hands back, so the bridge runs it on a pseudo-terminal
and splits those two halves across the network: a client opens the URL wherever the person is, and
returns the code. That is what makes a headless server signable-in from a phone that has no shell
on it.

## One turn at a time

A session runs one turn. A prompt that arrives while a turn is in flight is queued behind it and
started when that turn ends, so a phone and a desktop can both drive one session without two
`claude` processes running against one transcript in one working directory, each blind to the
other's edits.

The session goes `idle` only when nothing is left waiting, which is what stops a client's own
send queue from draining into turns nobody asked for. Stopping a turn pauses the queue behind it.
`/clear` refuses while a turn is held, because pulling the transcript out from under a running
turn loses it; fork instead. A turn started outside this bridge — an interactive `claude` in a
terminal — cannot be serialized against, so `/message` still answers `409` for that case alone.

## Shared queue

A message queued behind a running turn lives on the bridge, not on the device that queued it, so
every client of the conversation shows the same queue and can edit or cancel it. The bridge drains
it: when a turn closes (a compaction is a turn, so it is respected) the head starts, unless the
queue is paused.

An item is `{id, text, kind, model?, effort?, attachments, createdAt}`. `kind` is `prompt` or
`command` (a slash command such as `/compact`). `attachments` is metadata only, `{mime, filename,
size}`; the bytes arrive once, with the enqueue, as `dataBase64` exactly as `POST
/sessions/:id/message` takes them, and are kept under the session's attachments directory until the
item starts or is cancelled.

### Chats that read and ask each other

`/status` says `peers: 2` when a message may name another chat. The entry rides in `peers` beside the
models, with `chat: {sessionID, title}`, `role: "ask"` and the model the chat runs on; the agent that
gets the message is given two tools, `chat_read` and `chat_ask`, and reads which chats it may name in the
`<peers>` block after the person's words.

A question becomes a message in the chat it is put to, in that chat's own line, under a
`<peer-task … kind="chat" session="<asking chat>">` header. It is followed as a run, which
`GET /sessions/:id/subagents` carries as `peer` with `chat` and `question`; `waitingForTurn` is the state
of one that stands behind what that chat is doing. The answer goes back to the chat that asked, and wakes
it when nobody there is waiting for it.

A chat on another machine is reached with a grant from that machine: the client asks it with
`POST /peers/grant {leadSession, leadMachine, chats: [<session>]}` and puts the answer in the entry's
`grant`. It opens `GET /peers/chats/:id?before=` and `POST /peers/runs` with `chat`, for the chats it
names and for a day. A grant is never logged.

### Large files and videos

`/status` says `uploads: 1` when the bridge takes them. A client opens an upload the moment a file is
picked, sends its pieces while the person is still writing, and names it in the message as
`{mime, filename, upload: <id>}` where `dataBase64` would be. An upload is used once and forgotten after
a day; a message naming one that is gone or not complete is `410` with `reason: "upload_gone"`, and the
client sends the file again.

An agent reads pictures, not film. A video is read before the message goes to the agent, which the
request waits for, a minute at most, and the prompt carries an `<attached-video>` block: where the file
is, its length and size, sheets of its frames with the time over each, the same frames at full size, and
the words said in it when the client sent them (`words: [{at, text}]`, heard on the
device). For a closer look the agent runs the command the block names, `tailscode-server clip <video>
[from] [to]`: one time gives that frame at full size, two give the stretch between them. Frames are read
with ffmpeg on Linux and with AVFoundation on a Mac.

- **Not in the transcript until it starts.** A queued item has no user message. The message is
  written and broadcast when the item starts, as a normal send does.
- **Stop pauses.** `POST /sessions/:id/abort` ends the running turn and sets `paused`; the items
  stay. A new message, an enqueue or `POST /sessions/:id/queue/resume` clears it.
- **Restarts.** The queue (items, attachment files, `paused`) is kept in the turn journal
  (`turns.json`). A queue restored after a restart comes back `paused: true`, so nothing runs
  unattended after a crash.
- **Old clients.** `POST /sessions/:id/message` stays. Sent while a turn runs, it becomes an item
  with a bridge-made id, so a message from an old client shows in new clients' queues.
- **Events.** Every change (enqueue, edit, cancel, the start of an item, pause, resume, restore)
  is an SSE frame `{"type": "queue", "queue": [Item], "paused": bool}` carrying the whole
  snapshot, also on `/stream`. The hello of `/sessions/:id/events` includes the snapshot when the
  queue is non-empty or paused. `GET /sessions/:id` carries `queue` and `queuePaused`.
- **Order** is arrival order at the bridge; there is no reordering.

## Files on another computer

`/status` says `fusion: 1` when the bridge reads files from the person's other bridges. A client does
nothing for it: it asks the bridge its chat is on, as ever.

**What is fused.** `GET /files/content`, `GET /files/raw` with everything it takes (`fit`, `rev`, `tool`,
`Range`), `POST /files/ticket` and `POST /files/model` with the
reads on their tickets, and `GET /attachments/:session/:name`. When
nothing exists at the path here, the others are asked at once for the first byte of it, and the first to
have it is sent the request as the client made it. A path under `~` is therefore read against the home
folder of the computer that answers. The answer is streamed, never held whole and never kept on disk. Who
had a file is remembered in memory for ten minutes past its last read, so a film being sought through is
not looked for again and comes from one computer. A ticket is this bridge's own; the other's stands behind
it and is renewed when that bridge has restarted. A preview, a playable copy or a model's view is made by
the computer that has the file, as it would be for a chat of its own.

**The rules.**

- A file that exists here is always the answer, also when it is refused for its size or its kind.
- Only a request let in with the password, or from a device on the person's own Tailscale account, is put to
  another bridge. One let in by a name in `BRIDGE_TAILNET_AUTH` is answered from here alone.
- A bridge is asked with its own password or this computer's tailnet identity, never with what the client sent.
- Every such request carries `X-Tailscode-Fused: 1`, and one that carries it is answered from the disk here,
  so none goes round in a circle. A bridge from before fusion answers it as any other read.
- A bridge that does not answer within 2.5 s is not asked again for 15 s.
- A bridge found on the tailnet is remembered for a week after it last answered, by name and address alone
  (`seen-servers.json`), so a restart here does not forget a computer that is asleep.

**What a miss says.** `404` when every one of the person's bridges was asked and none has the file. `503`
with the name of the computer in `error` when one could not be asked, because then nobody knows: a client
takes a 404 for good, and a file on a computer that is asleep would stay lost after it woke. A bridge that
refuses this one does not count until it is linked.

**What is not fused.**

- `GET /files`, the listing. Apps choose the folder of a new chat with it, and one that is only on another
  computer would start a chat here in a folder that does not exist.
- `/git`, `/git/diff` and `/git/commit`. They speak of the folder a chat works in, on the computer it works on.
- Sessions and everything under them, `/stream`, `/terminals`, `/agents`, `/commands`, `/schedules`,
  `/experts`, `/horizons`, `/work`, `/search`, `/usage`, `/projects/icon/:id` and `/renders/wait`. A client asks each
  bridge for its own, so an answer from another would be there twice, or show a chat that a message sent
  here would not reach. The pictures and files such a chat names are fused.
- Everything that writes or runs: messages, uploads, settings, updates. They happen where they were sent.

## A turn the machine cut off

Every turn is journaled. When the bridge starts, each turn the journal says was open gets a
verdict: the transcript closed cleanly (**completed**), the `claude` process from before is
somehow still alive (**still running**), or the machine died under it (**interrupted**). An
interruption is a state, not silence: it records the progress the transcript proves — tools run,
files touched, commands issued, how far the answer got — and surfaces on the session
(`Session.interruption`, `SessionSummary.interrupted`) until someone acts on it.

A turn the server itself ended to free memory is an interruption too, and says so: `cause` is
`"memory"`, `bytes` what its processes held, and `picksUp` whether the server goes on with it by
itself. Its row in `GET /sessions` carries `pending: {since, reason, bytes?, picksUp}` until it goes
on, is dismissed, or gets a message, which takes it back. With `picksUp` false it waits for the person
like any other interruption. Absent `cause` means the machine went down ([docs/recovery.md](recovery.md)).

`POST /sessions/:id/resume` continues the turn with a composed brief telling the model what its
own transcript says it already did — never a blind re-send of the original prompt. `dismiss` sets
it aside; `auto-resume` (per session, or `BRIDGE_AUTO_RESUME=1` machine-wide) does the resuming
without being asked. **While an interruption stands, unattended continuation is off for that
session** — nothing carries on by itself until it is resumed or dismissed, which is a cost a
client is expected to state on its card rather than leave a person to discover.

Both presses answer in a shape a client can act on without guessing. A refusal names a machine-
readable `reason` beside the sentence — `already_resumed` is not `nothing_interrupted`, and only
the first means the card should stay and start saying the work is going again — and carries the
interruption the server actually holds (`null` when there is none), so a conflict corrects the
client's card instead of dead-ending it. Resume answers on `/sessions/:id/interruption/resume`
too, because shipped clients post that path.

## Transcript discovery

The bridge also surfaces every local Claude Code CLI session as a first-class bridge session —
the CLI's transcripts under `~/.claude/projects` (the folder `CLAUDE_CONFIG_DIR` names has them
instead where it is set, and `BRIDGE_PROJECTS` overrides both) are the
single source of truth. `GET /sessions` merges them into the list (newest first),
`GET /sessions/:id` parses the transcript into the message model above, and the first write
(`message`, `fork`, `clear`) adopts the transcript into the store and resumes the underlying
Claude session — a chat started in the terminal continues seamlessly from any client, in the
project directory it was started in. A discovered chat wears the name Claude Code shows for it: the
one the person gave it with `/rename`, else the one Claude Code wrote, else its first prompt; it
keeps that name when it is adopted, until the conversation turns to something else. One whose last
turn stopped at a question nobody has answered carries `asks` on its summary for three days,
`{id, text}`: the id of the call that asks and the question's words, so a list can say it waits on
the person before anybody opens it. `DELETE` on a discovered session hides it from the list
(persisted next to `BRIDGE_STORE`) without touching the transcript on disk.
Discovery is incremental: files are re-parsed only when their mtime/size changes.

Because the transcripts are all there, they are also searchable: `GET /search` fans one query
out over the whole transcript directory — subagent sidecars searched with their parent — bounded
from the inside, and honest when it ran out of time rather than silently partial.

## SSE events

Each event on `/sessions/:id/events` is one `data: <json>\n\n` frame:

| `type` | Fields | Meaning |
|---|---|---|
| `message` | `message` | Full message upsert — the user's message echoed back, the empty assistant message that opens a turn, and the final assembled assistant message (reasoning + tool + text parts) that closes it |
| `delta` | `messageID`, `delta` | Incremental assistant text chunk; append to the message's text |
| `tool` | `messageID`, `tool` | Tool call upsert — first with `status: "running"`, again with `output` and `completed`/`error` |
| `status` | `status` | `"running"` when a turn starts, `"idle"` when it ends |
| `goal` | `goal?` | The session's `/goal` changed; the field is absent once nothing is being pursued |
| `compaction` | `phase`, `error?` | A compaction started, finished, or failed — the turn is still running throughout. The seam itself arrives as a `system` message upsert with one `compaction` part, carrying the numbers at once and the summary once the transcript has it; what the model says after it is a new assistant message |
| `background` | `tasks?`, `task?`, `since?`, `stalled?` | The background work the conversation's process carries changed; absent fields once nothing is running. No turn is open either way |
| `queue` | `queue`, `paused` | The shared queue changed (see Shared queue); the whole snapshot |
| `retry` | `retry?` | An open turn is waiting on Anthropic between attempts: the attempt, the reason, the HTTP status and when it tries next; absent once an answer arrives or the turn ends |
| `permissions` | `permissions` | What the open turn's agent is waiting on the person's leave for changed: the whole list of `{id, title, tool, toolCallID, offers, askedAt}`, empty once nothing is asked |
| `revert` | `revert?` | A conversation was wound back to one of the person's messages (the revert as `POST /sessions/:id/revert` answers it), or, with no `revert`, the revert was undone |
| `revertCommitted` | `messageID` | The standing revert was made final: the messages from `messageID` on are gone from the conversation |
| `chapters` | `chapters`, `revision` | A conversation's chapters changed — one opened, one renamed or summed up, or a clear dropped them; the whole list and its revision |
| `interrupted` | `interruption?` | A turn was cut off by the machine, with what it had already done; the field is absent once it is picked back up or dismissed |
| `error` | `error` | Turn-level failure (e.g. the `claude` binary could not be launched). A turn with an agent other than Claude also keeps it as `error` on its last answer, so a client that reads the chat later still learns why it stopped; when nothing else was said, that answer has no parts |

A subscriber gets a `status` frame immediately on connect, so a client that attaches mid-turn
knows the session is running without waiting for the next token.

## Waiting on a turn

`GET /sessions/:id/wait` is for a client that is about to stop listening — the app going to the
background, a process handing the question to something that isn't a live socket — and wants to
be told, once, when there is finally something to say. It carries no cursor and no state: any
number of these can be open on one session at once, a client that already knows how the turn ended
gets the same answer as one that never asked before, and it is safe to hand to a background
URLSession because the request has no side effect and asking twice changes nothing.

The response starts arriving at once — a single `\n` the moment the connection opens, so the
headers and a first byte leave immediately — with another `\n` every ten seconds while the hold
continues, and finishes with exactly one JSON object. A dropped connection is not an answer: it is
silence, and the only thing to do with silence is ask again.

```json
{"state":"ended","waited":true,"ending":"finished","title":"Fix the queue","toolCount":4,
 "background":1,"duration":192.4,"lastMessageID":"…","endedAt":"2026-09-25T16:19:55Z",
 "text":"…","prompt":"…"}
```

`state` is `"ended"` (nothing is queued or running any more), `"needsYou"` (the turn stopped on an
`AskUserQuestion` it is still waiting to have answered), or `"running"` (the hold reached its cap
and the turn is still going — ask again). `waited` is `false` only when nothing was open the
moment the request arrived. Every other field is omitted, never written `null`, when this bridge
has nothing to say about it; `ending` is one of `finished`, `answerless`, `failed`, `interrupted`,
`cancelled`, `question` — the same vocabulary the app's Live Activities already read, so a card and
a `/wait` answer for the same turn never disagree. A hold is capped at `BRIDGE_WAIT_MAX` seconds
(default 10800, three hours); past it the answer is `{"state":"running","waited":true}` and the
caller is expected to open another wait rather than treat it as an ending.

`?until=settled` holds past the turn's end until the conversation's work is over: nothing running,
nothing carried in the background, nothing queued, and ten seconds of quiet. The answer says
`"settled": true`, and `duration` and `toolCount` cover the whole stretch, so a phone says one
piece of work is done once rather than once per turn. A bridge that predates it answers at the
turn's end and leaves `settled` out.

This bridge runs Claude with a fixed permission mode, so no Claude turn ever stops on an
interactive approval prompt, and a hosted agent's turn held on a permission card is a running turn
to `/wait`: `state: "needsYou"` here only ever means a question, never `ending: "approval"`.
That case, and `ending: "lost"`, are carried on the wire for the app's sake (the same vocabulary
covers every backend) but `/wait` does not produce them. The Live Activity card is where a held
permission shows: its detail reads `approval` from the ask until the answer.

## One stream of everything

A client watching many sessions doesn't want one socket per session. `GET /stream` is protocol 2:
a single sequenced SSE stream of everything — a `hello` frame on connect, `session` frames
carrying the per-session events above, `list.upsert`/`list.remove` as the chat list changes,
`agents` frames as subagents come and go, and a heartbeat every 10 seconds so a dead link is
noticed rather than trusted.

Every frame except the heartbeat carries `id: <epoch>:<seq>` (heartbeats are unsequenced so
they never advance `Last-Event-ID`). Reconnect with `Last-Event-ID` (or `?since=epoch:seq`)
and the bridge replays the gap; when the window is gone — or the epoch changed because the bridge
restarted — it answers `reset` and the client refetches instead of guessing. `GET /status`
advertises `proto: 2` and the current `epoch`, so a client knows before subscribing.

## Commands and goals

`GET /commands` lists what a `claude -p` turn will actually resolve: the built-ins worth running
from a client (`goal`, `recap`, `compact`, `context`, `usage`, `init`, `review` — the CLI's other
commands either need an interactive terminal or duplicate controls a client already has), plus
every command file on the machine — `~/.claude/commands`, `<directory>/.claude/commands`, and each
installed plugin's, namespaced `plugin:command`. `AgentCommand`:
`{name, description, argumentHint?, source: "builtin"|"user"|"project"|"plugin", scope?}`.
Running one is just sending `/name args` as a message; there is no separate route.

`/goal <condition>` makes the agent keep working until the condition holds, which is the one piece
of state worth setting from a phone and then walking away from. The CLI records it in the
transcript as `goal_status` attachments, so the bridge reads goal state from the same incremental
fold that serves messages and reports it as `Session.goal`, as a `goal` SSE event when it changes,
and in the turn-end push (`Goal reached: …` rather than `Done in 2m · 6 tools`). A goal survives
the bridge respawning the conversation's process with `--resume`: the CLI restores it from the last
`goal_status` record unless that record is met or failed.
`GoalStatus`: `{condition, met, failed?, reason?, iterations?, durationMs?, tokens?, updatedAt?}`.

## Models, effort, ultracode

A session's model and effort default to what the **machine** would use: when `BRIDGE_MODEL` /
`BRIDGE_EFFORT` are unset, the bridge reads the CLI's own `~/.claude/settings.json` (`model`,
`effortLevel`) and re-reads it whenever the file changes — a `/model` pick in a terminal changes
the next chat from a phone, no restart. Both remain overridable per session and per message.

Effort `ultracode` is real: the turn runs as `--effort xhigh` plus `--settings
{"ultracode": true}`, and because print mode ignores the CLI's own keyword, the bridge also
honors the word `ultracode` appearing in a prompt. A session that ran ultracode keeps reporting
it even though its transcript can only spell xhigh.
opencode and Oh My Pi answer the word from their own plugins; the bridge launches DeepSeek
Harness with a profile overlay whose system guidance tells its `workflow` tool that the word asks
for multi-agent orchestration, and whose title provider keeps sessions named from their prompts.

## Money

`GET /sessions/:id/spend` prices a whole conversation from the CLI's own JSONL, turn by turn,
across the four token tiers (output, fresh input, cache written — 5m/1h split — and cache read).
`GET /analytics` does it for the whole machine: every transcript plus every subagent sidecar
folded into one ledger — totals, a per-day series, models, projects, tools, compactions,
records — cached per file, nothing stored beyond the cache. Both are **API-equivalent
estimates**, marked as such: a subscription bills a flat fee, so the figure is what the tokens
would have cost, never a bill.

## The repository, read

A transcript can't tell you where a change lands, so the bridge reads the project's git tree —
and only reads it. `GET /git` returns the branch and its upstream drift, porcelain-v2 status with
per-file numstat, recent commits, and any merge/rebase/cherry-pick left half-done; `/git/diff`
and `/git/commit` serve one file's patch and one commit's detail. The directory comes from
`?dir=` or `?session=`'s working directory. Nothing stages, commits, pulls or pushes: a change
made from a phone is a change nobody reviewed on the machine that has to live with it. A
directory outside version control says so.

Several chats often share one checkout, so a changed path carries the chat whose write it is
when that can be traced (`owner`: `sessionID`, `title`, `active`). The transcripts say it: a file
belongs to the chat whose file edit of that very file was running when it was last written, and
failing that to the only chat whose shell command named the file while it was written. The last
two weeks of edits and commands are read once at start (a few seconds, in the background) and
only what is appended after that. `ownersTraced` is false until that first reading is done, and
true with no `owner` on a path means the path was looked for and not found, which is what a file
written by a person, a build, or an agent the bridge does not host reads as.

`GET /work` answers the other question a repository can: which conversation made which commit.
Nothing is written into a repository to know it, no trailer, note or hook. Every `git commit` a
conversation ran is in its transcript with the time it ran, and every commit is in the log with
its subject and the time it was written, so the two are joined: a commit belongs to the
conversation whose command names its subject, and failing that to the only conversation
committing in that repository at that second (`sure` is false for those). A rebase or an amend
moves a commit's time and keeps its subject, so it is still placed. Each row carries the commit,
its conversation's id and title, the paths it changed, whether a remote has it (`pushed`, absent
for a repository with no remote) and the nearest tag that holds it (`release`). Transcripts are
read once and the reading is kept beside the session store (`work-ledger.json`), so only what a
conversation appended is read again; `complete` is false while the first pass over a machine's
history is still running.
