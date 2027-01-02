# Changelog

## 1.111.0 — 2027-01-02

- **Horizons: goals that take weeks.** Say what something should come to, and this computer works on it by itself: every day, every weekday or every week an agent wakes, reads where things stand, does what moves the goal most, and leaves a report. Each time is a fresh conversation, so nothing depends on one chat that grows too long; what carries over is the goal, your rules, its own notebook and the reports before.
- **Measured by the computer, not by the agent.** Give a command that prints a number and it is read once a day, whether or not an agent woke. The line towards your target shows what was counted. When the target is met, an agent checks that it is real before the goal counts as reached.
- **It asks only what you alone can decide.** A question waits in the horizon with its answers ready to press while the rest of the work goes on, and your answer wakes the next round. You can tell it something at any time.
- One notification for each round that has news or a question, none for a round with nothing new, and none between ten in the evening and eight in the morning. Four failed rounds in a row pause the horizon.
- Apps that know horizons show them in a place of their own; the next Tailscode does. Until then a round is listed like any other chat. `GET /horizons` and the routes under it are in [docs/protocol.md](docs/protocol.md#horizons).

## 1.110.0 — 2027-01-02

- **A notification about finished work says what was achieved.** It used to quote the last thing the agent said, which after an hour of work is often a note about the last small step. The model you run yourself now reads the whole stretch of work, from what you asked to the final answer, and writes one or two sentences about the result.
- It is the model your phone has under Your model, and it is asked only on your own network, only while it is already loaded, and for twenty seconds at most. What looks like a password or a key is taken out first. Without such a model the notification quotes the answer as before. It needs the next Tailscode for iPhone and iPad, which tells the server which model is yours.
- **A phone this server cannot push to gets the words too.** A server without a push key now answers the phone's own wait with what the agent said and what you asked, so that notification is no longer only "Finished".

## 1.109.2 — 2027-01-02

- **Naming a model with @ counts for one message.** Once you had named a peer, the chat's own model went on handing it work for the rest of the chat. It now does the work itself from your next message on, until you name somebody again, with @ or by saying the name. Runs a peer already has go on, and their changes can still be read, answered and applied.
- **A model you only spoke to is not a helper.** A message that opens with @opus is answered by Opus in the chat. After that the chat's own model could also start Opus on tasks of its own; now it cannot, and it is told that the talk is over when you speak to it again.
- **Rewriting a waiting message minds who it is for.** Take the @ out of a message that waits in the queue and it goes to the chat's own model.

## 1.109.1 — 2027-01-01

- **A chat with Oh My Pi or opencode no longer looks busy for good.** When such an agent ended while one of its background jobs was running, nobody wrote down that the job was over, and the chat went on saying that it works. A job counts as running now only while the agent that started it is still there. A chat like that also held back the server's own updates, which wait until nothing runs.
- **Stop background work ends the jobs of Oh My Pi and opencode too.** The button only knew Claude Code's. It now ends the agent's process and everything that process started; the next message starts the agent again in the same chat, and it is told that you stopped the work. If nothing was running behind what the chat said, the press clears it.
- **A bare Linux is told what it is missing.** On a server image without SQLite the installer shows the one line that installs it, and runs it if you say yes. Before, it fell back to building from source, which needs Swift. A Linux without systemd is told how to turn it on, or how to start the server by hand.

## 1.109.0 — 2027-01-01

- **Your phone finds this computer by itself.** When the install finishes, or when you run `tailscode-server pair`, the server introduces this computer to the iPhones and iPads on your own Tailscale account. Open Tailscode there and it is on the screen, with Connect under it: no code to scan and no link to send. The next Tailscode for iPhone and iPad listens for it while its setup is open; until then, and on any other device, the code works as before.
- Only your own devices are called, never a shared one or somebody else's. The line that is sent holds this computer's name and address and no password, and a server that wants a password calls nobody. It stops after an hour.
- **The install offers to bring Tailscale.** If it is missing, the installer asks, and on a yes runs Tailscale's own installer on Linux and signs in with a code your phone can scan, or opens the download page on a Mac. It asks first, and a no changes nothing. `BRIDGE_ASK=0` never asks.

## 1.108.2 — 2027-01-01

- **Opening the list of agents is quick again with Oh My Pi installed.** Looking for models Oh My Pi gained since it was last checked took one to two seconds, and every request for the agents waited for it. The server answers at once now and looks in the background, once a minute at most. A list that can never match exactly is tried once and not again on every request.
- **A DeepSeek account with two currencies shows the one that has money in it.** The first one listed was shown, so an account topped up in dollars could read as empty beside an unused purse in yuan. The other purse is named with what it holds.
- **The balance and usage readers ask a provider once for everybody.** Two apps open at the same time made two calls for the same number. After a failure the server rests a minute before it asks that provider again, unless the key changed, and what it read last stays for a day. When DeepSeek refuses, the card says why in words.

## 1.108.1 — 2026-12-31

- **A turn an agent could not finish says so in the chat, and why.** When opencode or another hosted agent gave up in the middle of its work, the reason went out once and was not kept: the chat then read "Done" over a turn with no answer. The reason stays on the turn now, so the apps show their "The turn failed" card with Try again, also when the chat is opened later.
- **The reason is the provider's own.** A free OpenRouter model whose shared pool is full only said "Provider returned error". It now says that the model is rate-limited upstream, and a day's free requests being used up says when they come back. A full pool marks that one model as limited, not everything on OpenRouter.

## 1.108.0 — 2026-12-31

- **The Ollama Cloud windows show without any key in the app either.** Same road: the server reads `ollama.com/api/usage` with the key opencode already keeps (or `OLLAMA_API_KEY`), answers `GET /usage/ollama-cloud`, and the apps fold the session and weekly windows in like any other provider's report — a copy from the App Store shows them too, and a computer with no Ollama key says nothing.

## 1.107.0 — 2026-12-31

- **The DeepSeek balance shows without any key in the app either.** Same road as OpenRouter's: the server reads `api.deepseek.com/user/balance` with the key opencode already keeps (or `DEEPSEEK_API_KEY`), answers `GET /usage/deepseek`, and carries the currency the account names its money in. The apps fold it in like any other provider's report, so a copy from the App Store shows the card too, and a computer with no DeepSeek key says nothing.

## 1.106.0 — 2026-12-31

- **The OpenRouter balance shows in the app without any key in the app.** OpenRouter meters its models by the account's prepaid credits, and the machine that spends them is the one that can read them: the server asks `openrouter.ai/api/v1/credits` with the key opencode already keeps (or `OPENROUTER_API_KEY`), and answers `GET /usage/openrouter` beside the grok and opencode-go routes. The apps fold it in like any other provider's report — a card of the money left, and an empty balance standing as the wall it is — so a copy from the App Store shows it too, and a computer that holds no OpenRouter key says nothing.
- **A phone's download shows the truth on its Lock Screen.** The server counts the bytes it sends for each download and puts the phone's card right while the phone sleeps (`POST /files/downloads/card`). A file read from another of your computers is counted the same way.
- **A file on one of your computers opens in a chat on another.** An agent often names a file that is on your other computer. The app asked only the server the chat is on, and showed "not found on the server" for a video that was there all along. A server that has no such file now asks your other servers and passes the file through as it arrives: pictures, videos with seeking, songs, 3D models, text files, and what was attached to a chat there. The apps need no update, and the other computer's server needs none either.
- There is nothing to set up between computers on one Tailscale account, since their servers already let each other in. `GET /fusion` lists the ones that were found. For any other two, run `tailscode-server pair --link-only` on one and `tailscode-server link '<that link>'` on the other, once.
- A file on the chat's own computer always comes first. Only you are read to from your other computers, not somebody `BRIDGE_TAILNET_AUTH` lets in to one of them. No agent, command or change moves to another computer: it only gives you the file, and makes the small picture, playable copy or 3D view it would make for a chat of its own.
- **A file is only called missing when every computer was asked.** While one of yours is asleep, a file that is not found says "couldn't load, try again", and opens once that computer is awake. The apps never ask twice for a file they were told is missing. A computer that is off costs one wait of a few seconds at most, then none for a while, and one that has not been up for a week no longer counts.
- `BRIDGE_FUSION=0` turns it off.
- **An update on a busy computer is not called failed while it is still starting.** The server looked at its installer two seconds after starting it, and one that had not said anything by then was taken for dead. It went on and put the new version in place, and nothing loaded it. It has two minutes now.

## 1.105.3 — 2026-12-30

- **Killing a background job no longer puts a failed tool call in the chat that hears about it.** Oh My Pi reports the end of a job against the call that started it, in whatever turn the job finishes; that report used to open a new call of its own in the turn that received it, marked failed, so a chat working fine wore "Hit an error: trying again" on a phone.

## 1.105.2 — 2026-12-30

- **A script that asks Claude no longer fills your list.** When an agent in a chat runs `claude -p` to get answers for itself, each run showed up as a chat of its own, a hundred of them in a few minutes. They are left out of the list now. A Claude you start yourself, also from a shell a chat opened, is listed as before.

## 1.105.1 — 2026-12-29

- **A 3D model is shown even when the answer forgets to name it.** An agent makes a model by running a script, and the script knows the folder while the command and Blender's own words do not. The server now follows the command to the file it saved. Of 14 real runs of Claude asked for a model, it had found 4 by itself and now finds 14. This works for every agent you use, not only Claude Code.
- A model your agent only opened is still not shown, and a copy exported beside the Blender file is not shown twice.

## 1.105.0 — 2026-12-29

- **A 3D model your agent makes can be turned in the chat.** When an answer names a Blender file, or a USDZ, GLB, FBX, OBJ, STL or PLY, the server has the Blender on its computer take a picture of it and make a copy a phone can turn, lit as the scene is lit (`POST /files/model`). It is done once for each version and kept for two weeks, in at most 1 GB.
- An older answer keeps the model as it was then, also after the agent has saved over it.
- The file is only read, and scripts inside it do not run. The computer needs Blender; without it a GLB or a USDZ is still shown.
- `BRIDGE_BLENDER` names a Blender the server does not find by itself.

## 1.104.0 — 2026-12-29

- **A chat stopped to free memory goes on by itself.** The server ends the chat that holds the most when the computer runs out of memory. Until now that chat was pinned and waited for you to write to it. Now its turn is set aside, and the server goes on with it once the computer has been quiet for a minute and has room for what the chat held: one chat at a time, the one that has waited longest first. Its model is told why it stopped and to use less memory at once.
- The apps list such a chat under Pending (`pending` on a row of `GET /sessions`; `cause`, `bytes` and `picksUp` on its interruption). An app from before this shows it as a turn that was cut off.
- A chat that is stopped again each time it goes on is tried three times, with a longer wait before each. Then it is pinned and left to you. A message from you takes a waiting chat back at once.
- A chat with nothing under way is no longer pinned when something it had left running is ended.
- `BRIDGE_PICK_UP` sets how many seconds the computer must have been quiet, and `0` leaves every such chat to you.

## 1.103.1 — 2026-12-29

- **A finished run's line says what came of it.** The line on a model's card was the first sentence of everything it said, and that opens with what it was about to look at ("one last check on where the flag goes"). It is now read from its closing words, and takes the next sentence too where the first is only a few words ("I changed nothing.").

## 1.103.0 — 2026-12-29

- **A model called by name answers you in the chat itself.** A message that opens with `@opus` used to be handed to the chat's own model, which was then asked to lead Opus; with a small local model in the chair that went nowhere. Now Opus joins the chat as a guest, reads what was said so far and answers you under its own name (`speaks` on a sent peer, `speaker` and `addressed` on a message, `peers: 3` on `/status`). A model named further into the sentence is still one the chat's own model hands work to.
- **The models can talk to each other in front of you.** One that has something to put to the other opens a paragraph with its handle, and the other answers in the same chat, one at a time and at most eight times to one message of yours. Stop, or a message you send meanwhile, takes the word back.
- A guest on the same computer works in the chat's folder. A guest on another computer reads and answers and changes nothing. What it wants to run is asked for as any peer's.
- An app from before this shows a guest's answers without the name.

## 1.102.0 — 2026-12-29

- **Your plan's limits have a price.** Anthropic says how many percent of a week are gone, never of what. That percent follows what the same work would cost at API prices, to within its own rounding, so the server now counts what the chats on its computer cost since each window opened and sends that beside the percent. An app that hears every computer on the account adds the parts up and knows what a full week is worth, which is what lets it show your limits and each chat's cost in a unit you make up.
- The count is read from Claude Code's own transcripts, only what they gained since the last look, and never leaves for anywhere but your apps. The first look at a busy week takes some seconds and runs behind everything else.
- A computer that cannot read the plan itself, a Mac whose sign-in is in the Keychain for one, sends what it spent and when, so its part is counted too.
- **Costs follow today's prices.** Every model of a family had one price, left from older models, so a chat with Opus 5.6, Sonnet 5.6 or Haiku 5.5 read far too high. Each version now has its own, with its own price for what is read from the cache.

## 1.101.0 — 2026-12-29

- **A chat started without a folder says which project it worked on.** A quick ask runs in a folder that belongs to no project, so the list could only name the computer. The server now looks at the files its agent changed, ran commands on and read, and sends the project they belong to (`workedIn`). No model is asked. A worktree counts as its repository, a folder of apps names the app, and a chat that touched two projects about as much says so. The chat still resumes where it started.
- Chats from before this release get theirs too: the server reads through them once in the background, newest first.
- A project that ships an app icon has it sent to the apps (`projectIcon`, `GET /projects/icon/:id`).

## 1.100.0 — 2026-12-29

- **Your own apps no longer slow down while agents build.** With "Leave my fast cores free" on, an app that an agent had opened, updated or restarted for you stayed on the agents' cores for as long as it ran, beside every build. On a 14700K with 28 compilers at work such an app missed 99% of its frames at 120 Hz; the same app free to use every core missed none. The server now looks for the programs that have something on your screen and gives them every core, whoever started them, Steam and the games it starts among them.
- **A build that steps out of the server's sight is followed.** Agents often run a big build with `systemd-run --scope` to cap its memory, which gave it the same share of the processor as each of your apps, and left it on every core after you came back to the desk. Such a build now runs only when nothing beside it wants the processor, and moves with the rest of the work.
- An app on a virtual display that an agent opened for a test stays with the agents' work.

## 1.99.0 — 2026-12-29

- **A computer whose NVIDIA card has no driver running says so.** Setting up pictures used to answer "no NVIDIA card" whenever `nvidia-smi` was missing or failed, which is how a fresh Linux install looks with the right card in it. The server now also looks at the hardware itself, and says that the card is there and what it lacks is its driver.
- The answer names the Linux the computer runs, so the app can say how a driver is put on there.

## 1.98.0 — 2026-12-28

- **A job that Claude watches no longer fills the chat.** Every line such a job printed set Claude going again, and each short answer to it ("Step 3 is running.") got a line of its own that said "Background agent finished: work it had left running", although nothing had finished. A run of such sentences now stands behind one line, which names the job, and shows the newest; the earlier ones are in the account of the work above it. Chats that are already full of them are tidied when they are opened.
- What you might miss always keeps its place: an answer you asked for, one about work that ended, a question, a file, a link, and anything longer than a sentence or two.
- In a chat read from Claude Code's own transcript, a line from a watched job is no longer shown as work that failed.

## 1.97.0 — 2026-12-27

- **An answer you asked for stays in the chat.** When a finished command, a message from another chat or a stop hook set Claude going again behind its answer, the server sent the new words with nothing in front of them. Every app took the two for one turn, showed the last words, often a line such as "nothing new", and folded the real answer into the account of the work above it, where it looked as if no reply had come. A line now stands between them that says what woke the agent, so both answers are shown. The apps need no update.
- The line names the command that finished, the chat that wrote or the hook that ran.
- Chats from before this release get the line where two answers of Claude Code stand one after the other, so answers that had gone out of sight are back. An older answer that a stop hook followed was stored as one message with what came after it, and stays as it is.
- A chat is named and split into chapters from what you wrote; the server's own lines no longer count.

## 1.96.1 — 2026-12-27

- **A chat's name no longer starts with "Title:" or "Tailscode Titler:".** The small model that names a chat was also shown the folder it ran in, called `titler`, and your whole CLAUDE.md, and wrote pieces of them into the name. It is now shown the conversation and nothing else, and a label it still puts in front is taken off.
- Names already stored with such a label lose it when the server starts. One you gave yourself is left alone.
- Naming a chat costs far less: on a machine with a long CLAUDE.md and several MCP servers, a call went from about 38,000 tokens to about 1,000.

## 1.96.0 — 2026-12-27

- **A chat can be told about another one.** Name one of your chats in a message and the agent you are writing to can read it and ask it something, on this machine or on another of yours. Until now you copied a session ID and the agent went looking through this server's files for it, and for a chat on another machine there was nothing it could do.
- The agent gets two tools. `chat_read` gives what was said in the chat and which files it made or changed, and disturbs nobody. `chat_ask` puts a question to that chat's own agent: it appears there under the name of the chat that asked, waits behind whatever is running or queued, and the answer comes back by itself, so nobody sits waiting for it.
- **Only what you name is opened.** A chat on another machine is reached with a pass that lists the chats you put in that message and lasts a day; every other chat there stays shut. An agent cannot set off a chat you stopped with messages waiting, cannot answer in your place where a chat waits for you, and two chats cannot ask each other in circles.
- Claude Code has the tools for peers and chats in front of it from the first turn, in a conversation that names one. It used to go looking for them first, and now and then put its first question with the wrong arguments.
- `/status` says `"peers": 2` where a chat can be linked, which is how the apps know to offer it.
- A chat whose title holds `<` or `>` no longer breaks the line that says who asked a peer to work.

## 1.95.0 — 2026-12-27

- **An agent can be shown a video.** An app could send pictures and small files inside a message, 8 MB at most, and a video not at all. A file of up to 4 GB now goes ahead of the message in pieces (`/uploads`) while the person is still writing it, goes on where it stopped when the network comes back, and the message only names it. `/status` says `uploads: 1`.
- **Claude and the other agents read pictures, not film, so the server reads the film for them.** The message carries sheets of the video's frames with the time over each, taken where the picture changes, so an error that stood for half a second is among them although a clock ticks beside it, the same frames at full size, and the words said in it when the app heard them. Half a minute of 4K at 60 frames a second takes about five seconds on a machine with nothing else to do. For a closer look the agent runs `tailscode-server clip <video> [from] [to]`, which the message tells it about. Frames are read with ffmpeg on Linux and with what macOS brings on a Mac.
- What people send is kept with its chat and goes with it: videos and other large files for thirty days after they were last looked at and 40 GB in all, the oldest first, and an upload no message named for a day.

## 1.94.1 — 2026-12-27

- **The note to the agent is little more than a third of what it was.** The server adds a few lines to the system prompt of every chat, to tell the agent where its replies are read, and they had grown to about 274 tokens that went with every request. They are about 101 now. What is left is what an agent cannot know by itself and gets wrong without: that you may not be at the computer, that Mermaid, LaTeX and HTML are not drawn, that a file's path shows the picture, video or sound, and that text you will send elsewhere goes in one block you can copy.
- The note no longer asks the agent to lead with the outcome. How an answer is written is yours to choose, in your own CLAUDE.md or in the app. It reaches new chats; one already begun keeps the old note until it is compacted, and `BRIDGE_CLIENT_NOTE=0` still leaves it off.

## 1.94.0 — 2026-12-27

- **Stop means stopped.** Stopping a turn freed Claude Code to take up whatever was waiting behind it, a message from another session or the report of a finished command, and the chat went straight back to work a moment after it was stopped. A turn Claude starts by itself within ten seconds of a stop is stopped too, before it says anything, and no app shows it. What was waiting stays in the transcript, where the next turn reads it, and anything a person sends runs at once.
- A stop no longer waits for an answer about a level change that was still on its way, and a turn that will not close after a stop is ended after five seconds rather than ten.
- A Claude Code or agent process that ignored being asked to end was never killed, because giving up on waiting for it was taken for it having gone. It is ended for certain now.

## 1.93.0 — 2026-12-27

- **A Live Activity lights the phone only when the work is over or the agent asks.** It lit at the end of every turn, although Claude may still be running a command it left in the background, a queue may be about to start the next turn, and Claude often speaks again by itself. The card now settles in silence and speaks once, ten seconds after the last of the work, by the same rules as the notifications the phone registered: when it's done, every turn, only failures, never, the shortest work worth hearing about, and the muted chats. A question and a request for leave light it at once, a request for leave for the first time.
- **No card is started for work that is only going on.** iOS starts a Live Activity from a server only with an alert, so every turn sent from a desk lit a phone that had no card up. A turn now joins the board a phone already shows, without a sound or a light, and a new card or board is started only when the turn waits on the person. The other turns at work join that board as it goes up.

## 1.92.0 — 2026-12-27

- **A chat says how long its agent has worked in it.** A list could only say when a chat last moved, which is not how much went into it. `GET /sessions` now carries `workedSeconds`, every turn that is over added together, and `turnStartedAt` while one is running, so an app shows the whole of it and lets it tick. The time between turns is nobody's work and is left out, and so is the time a question stood unanswered.
- It is counted for every chat there has ever been: Claude Code's from their transcripts, opencode's from its database and Oh My Pi's from the files it writes. The first count reads all of them, beside everything else and at low priority, about half a minute for 15 GB; from then on only what was written since is read. An agent that keeps no such record is counted from its next new chat on.

## 1.91.2 — 2026-12-26

- **Every compaction of a long turn says what it was.** A chat that worked for hours and compacted ten times on the way said the same thing ten times: each of them had the numbers of the last one, to the millisecond, and the time the turn ended. Each keeps its own now, and when it happened. Chats from before keep the numbers on the last compaction of a turn, whose they are, and the ones above it say only that they happened.
- A chat opened while it was compacting again could lose its "Compacting…" after a moment, because each read of the running turn dated its earlier compactions to that very moment and the app took one of them for the end of this one.

## 1.91.1 — 2026-12-26

- **The picture maker gives its memory back.** It was asked once a minute whether it was painting, and a picture takes a quarter of that, so one made between two looks was never noticed and the model stayed loaded: 15 GB of the computer's memory and as much of the card's, for good. It is let go of ten minutes after the last picture now, whenever that was.

## 1.91.0 — 2026-12-26

- **A computer sets itself up for making pictures.** Making a picture at home took a terminal, a ComfyUI, the right torch for the card and three model files in three folders. The Image Studio of the apps now asks the server on that computer (`GET /setup`) and one press there (`POST /setup/fix`) has it fetch all of it, about 23 GB, into `~/.tailscode-server/picture-maker` and start it as a service of your own. Every file is checked, a lost network goes on from where it was, and it goes on while no app is open and while the server is updated.
- It listens on this computer and on its Tailscale address and nowhere else, asks for no password, touches nothing of the system's, and gives the card's memory back after ten idle minutes. It takes Linux with an NVIDIA card of 8 GB or more. What stands in the way is said before anything is downloaded, and nothing is ever installed without the press. The README says how to take it away.

## 1.90.0 — 2026-12-26

- **A phone hears that a video is ready.** iOS stops an app half a minute after it is left, and a clip takes longer than that, so its Live Activity could only say that it should be ready, with no picture of it. The server now holds a request the phone leaves with it (`GET /renders/wait`) until the ComfyUI on the same machine is done, and its answer wakes the app, which puts the clip's own picture on the card. It asks that ComfyUI and no other machine, and only what stands in its line.

## 1.89.1 — 2026-12-24

- **A model says how much it can hold.** A machine whose agent knows the size of its models' windows, as Oh My Pi does for the ones a person runs at home, still sent every model out without it, and the apps guessed from the name. The server now asks each agent's own program, Oh My Pi and opencode, and the list of models carries what it answered. When an agent cannot say, what it said last stands.

## 1.89.0 — 2026-12-24

- **Icons are the same on every device.** The icons a person chose for models, makers, services and agents stayed on the device they were chosen on. The server keeps them now: `PATCH /choices/icons` folds a device's choices into the server's, the later one standing for each thing on its own, and answers with all of them, and every app that is open hears `choices` on `/stream` and has them at once. A choice taken back is remembered as taken back, so a device that was away does not bring it in again. The server does not read what was chosen, so one made in a newer app reaches the others through it unharmed. `/status` says `choices: 1`.

## 1.88.1 — 2026-12-24

- **A chat that is over leaves the Live Activity.** A chat read on one device ends its card on all of them. A phone that slept through that handed its card over again when it woke, and the server took it for a turn that was about to begin: it stood there as "Thinking", its clock running for days, and no ending could come for it. A card with no turn behind it is now taken off every device within two minutes, and those that stand from before go the same way once this version runs. A chat at work in a terminal keeps its card until its turn is over.

## 1.88.0 — 2026-12-24

- **A picture stays in its chat.** An agent draws a picture, looks at it, draws it again at the same path, and clears its folder when it is done. The server read every one of them from the disk, so all the earlier ones were the last one, and once the files had gone, opening a picture made it vanish from the conversation. Each picture is now kept as the call that made it or looked at it left it, and that is what the chat shows from then on, whatever happens to the file. This is also what the apps' new feed of everything a model saw is made from.
- The copies are in `pictures` in the server's cache folder: one that nobody has looked at for fourteen days goes, and there are never more than 1 GB of them. Films are not copied.

## 1.87.3 — 2026-12-23

- **An answer stands under the words it answers.** A message sent while its chat was still being read could be missing from what the server answered while the reply to it was there. The app put the message last, so the reply stood above it, and the page under the message stayed blank until the chat was read again. Sending the moment a chat opens does exactly that, as a first answer from Tailscode does. A chat's messages and the turn being written are now read in one step.
- **What a peer said and spent is still there later.** The messages of a chat nobody has used for ten minutes are put away on disk, and a lead that asked for a peer's finished run after that was told that nothing had been said in it and got no cost. They are read back now.

## 1.87.2 — 2026-12-23

- **A Claude Code folder that was moved is found.** Whoever sets `CLAUDE_CONFIG_DIR` in their shell has their chats, settings, skills and sign-in in the folder it names, and a service reads no shell: the server looked in `~/.claude`, listed no chat of theirs, and started a Claude Code that nobody was signed in to, right after the installer had said that it was. The installer now writes the folder into `config.env`, and the server and every `claude` it starts go by it. A server that is there already is not moved off the chats it shows: run the install line again and it says which folder it goes by and what to add for the other.

## 1.87.1 — 2026-12-23

- **Claude Code is found wherever it was installed.** The server looked for it in `~/.local/bin` alone, where its own installer puts it. Installed with Homebrew, npm, pnpm, Bun or a Linux package it is somewhere else, and there the installer said that Claude Code was installed and signed in while the server said that it was not there: no chat could be answered, and setting Tailscode up stopped at "install Claude Code". The server now looks in the place each of them uses, those of nvm, fnm, mise, asdf and Volta too, every time it needs it, starts it with the Node that was installed beside it, and the installer leaves it a note of where your terminal runs it from. `BRIDGE_CLAUDE` still names the program outright.
- **A copy that only your terminal can start is said to be one.** The installer tries Claude Code the way the service will start it, and where that fails it says to run `claude install` once, instead of calling it ready.
- **A chat from a terminal takes an answer at once.** For half a minute after its last word the server took such a chat for one still being written, and an answer to what it had just asked was turned down with "This session is running on the server right now". A turn that is over, or has stopped at a question, holds nothing back any more. One still at work does, and so do agents it sent out.
- **A chat says when there is no Claude Code to answer in it.** It said "Could not start Claude" whatever the reason was.

## 1.87.0 — 2026-12-23

- **A terminal chat wears the name Claude Code gave it.** A chat started in a terminal was listed under its first prompt, cut short. It now has the name the person gave it with `/rename`, else the one Claude Code wrote for it, else that first prompt, and it keeps that name when it is answered from Tailscode, until the chat turns to something else.
- **A list says which terminal chat has stopped at a question.** Every conversation in `GET /sessions` whose last turn ended at a question nobody has answered carries `asks` for three days, the call's id and the question's words, so it can stand among the chats that wait for the person before anybody opens it. Tailscode picks this up with CodingAgentKit 0.110.0.
- **Words typed while Claude was working are in the conversation.** Claude Code writes them into a transcript as an attachment, not as a line of their own, and a chat read from disk was missing them.
- **Reading transcripts costs far less.** The reader now works on a file's bytes and decodes only the lines that say something. Over the 315 chats of one Mac, reading every one whole went from 195 seconds of processor time and 3.2 GB of memory to 38 seconds and 188 MB, and the first list from 4 seconds to half a second. The reader is CodingAgentKit's `TranscriptKit`, the one Tailscode on a computer reads the same folder with.
- **Search answers sooner and finds more.** On the same chats a common word gave up at the time limit with 7 to 10 chats found; it now finds its 40 in 2 to 3 seconds. A word with a quote or a backslash in it is found, and so is one whose capital letter is not an English one, such as Finnish Ä, or whose accent was written the other way. A chat kept in two folders is counted once, with its agents, and one found by what an agent said is placed in its own folder and not in the agent's. A search that could not read a chat to its end says that there may be more.
- **A plan nobody has signed in to is not a failure.** On a machine that holds no sign-in, `GET /usage` and `/usage/grok` answered with a file error and backed off as if the service had failed. They now say `no_sign_in`, so an app can leave out a plan the person does not have. A Mac where Claude Code keeps its sign-in in the Keychain counts as one, because the server does not read the Keychain.
- **Neither a damaged number nor an accent stops the server any more.** A token count or a length of time nobody ever reached ran over in the first sum it went into, and the server went down with every agent it runs, again at each start for as long as the line was there. Such a number is now passed over. A search did the same where a match ended inside a letter, as "cafe" does in a "café" whose accent is written on its own. The search also reads its files instead of mapping them, because Claude Code may take back the end of one while it is searched.
- **An answer that broke off and was written again is read again.** Claude Code takes the broken one back out of the transcript and writes the next where it stood. A chat followed from a terminal then went on from the middle of the new one, and kept the broken words until it was read afresh.
- **A chat resumed from another folder is listed once.** Claude Code then keeps a transcript in both folders, and the chat stood in the list twice.
- **A chat read again is not sent again.** On a Mac the fields of a tool call were written in another order at every reading, so a chat that had been let go from memory looked changed, and the messages with tool calls in them were sent again to an app that already held them.

## 1.86.0 — 2026-12-22

- **Agents on a Mac get every core.** macOS holds a background service whose launch agent names no `ProcessType`, and everything it starts, to a few of the processor's cores, however idle the rest are, and nothing a running process asks for lifts it. On an 18-core M5 Pro an agent's builds ran on six: the same test build took 218 seconds under the server and 27 with the key. The installer now writes `ProcessType` `Interactive`, and a server installed before this adds that one key to its own launch agent the first time it starts and is loaded again under it, about two seconds in all and before any chat is read; macOS may announce the background item once more. The launch agent is put back as it was if macOS will not take it, one that names a `ProcessType` already is left alone, and `BRIDGE_SERVICE_SETTINGS=0` turns this off. Agents still run at `nice` 10, so what you do on the Mac yourself comes first.

## 1.85.0 — 2026-12-22

- **A Live Activity nobody can see is hardly pushed.** iOS shows neither the Dynamic Island nor the Lock Screen over the app a card belongs to, yet work moving on went to the card every 30 seconds while Tailscode was open, and the phone drew every one of them: on an iPhone Air with ten agents working the drawing took a full core and heated the phone. An app that registers a card with `inFront: true` now hears of work moving on every five minutes, and every 30 seconds again once it says it left. A question, an approval, a start and an ending still go at once. Tailscode picks this up with CodingAgentKit 0.109.0; an older app is pushed exactly as before.
- **A board with one long command on it is no longer drawn twice for every push.** The board asked the phone to redraw it when its quietest row fell quiet, also when that row had been quiet for minutes, so each push was followed by a second drawing a second later. It now asks only for a row that is still moving.

## 1.84.1 — 2026-12-22

- **Work that ended during a turn still reads as ended after a restart.** Claude Code writes the report of a workflow, an agent or a command that finishes while its turn is still running as an attachment, not as a line of its own, and the transcript reader skipped it. The chat was right for as long as the server that watched the turn kept it in memory; read back from disk, every such workflow lost its ending, its duration and its answer.

## 1.84.0 — 2026-12-22

- **A workflow is timed from its own launch.** A call that hands its work to the background now carries `launchedAt`, when it was made. Until now a client had only the time of the message holding the call, which is the time of the message's first word: in a long turn a workflow that ran four and a half minutes read as nine and a half. Tailscode picks this up with CodingAgentKit 0.108.0.

## 1.83.0 — 2026-12-22

- **A chat that ran at ultracode says so.** Tailscode sends ultracode as the hottest level with the word in the prompt, so the level a conversation recorded read `max` and an app that had not sent the turn itself showed it at that level. Every conversation in `GET /sessions` and `GET /sessions/:id` now carries `ultracode: true` while its latest turn the person asked for ran at ultracode, read from the level and the words it went out with; a plain turn after it takes it away, and work the agent left running coming back never changes it. A conversation from before this release is read from its last prompt. Tailscode picks this up with CodingAgentKit 0.107.0.

## 1.82.1 — 2026-12-22

- **A level the turn already runs at changes nothing.** Sending the level a running turn already has used to end its step and carry it on at the same level; it is now taken as already in force, with no step ended and nothing written to the CLI.

## 1.82.0 — 2026-12-22

- **A level changed while Claude works reaches the turn under way.** Claude Code fixes a turn's reasoning level when the turn starts, so a level picked in the middle of a long turn used to wait for the next message. `POST /sessions/:id/effort` with `{"effort": "xhigh"}` now hands it to the conversation's process at once: the turn finishes the step it is on, waits for every tool it is running rather than stopping one, and carries straight on at the new level, measured on a real turn as `low` before the step and `high` for every request after it. The step's end is not the end of the turn: one turn, one answer, no interruption written into the conversation, and the message that carries the turn on is the harness's own, kept out of what a person reads. A turn writing its answer takes the level at its next tool call; with nothing running it is the next turn's. Pressing Stop before the step ends withdraws the carry-on, so nothing starts after the stop. The conversation's recorded level stays what its last message set. `/status` says `effort: 1`; Tailscode picks this up with CodingAgentKit 0.106.0.

## 1.81.0 — 2026-12-22

- **Opening a long chat no longer waits for its whole history to be parsed.** Every read of a stored conversation looked for its goal by folding the agent's entire transcript, hundreds of megabytes for a long one. The goal is now found by scanning only what was appended, and a conversation is decoded off the actor every running turn writes through. Over the 24 longest chats on one Mac, the first read after a start went from 1,665 ms to 204 ms at the median and from 42.8 s to 7.0 s in all.
- **A re-read sends what changed.** A client that names `A-IM: tailscode-messages` beside the tag it holds is answered `226` with the messages that moved, instead of the whole conversation again. Finding that nothing changed takes 0.8 ms instead of 39. Tailscode picks this up with CodingAgentKit 0.105.0; an older app is answered exactly as before.
- **`GET /sessions/:id?last=N`** answers the end of a conversation, at most about 256 KB and always back to the latest prompt, so a chat a device has never opened shows its newest messages at once. `/status` says `tail: 1`.
- **Streamed words arrive in the order they were written.** Each piece of an answer was handed to the event stream in a task of its own, and on a busy machine two could swap places.
- **One line typed into an old terminal chat sends one line.** A transcript that had been let go from memory was reported as all new when it next grew, and the whole conversation went out to every connected app.
- An agent process writing its bookkeeping after the last word is no longer taken for a newer conversation, and `/wait` no longer folds a transcript nobody is streaming.
- Answers are gzipped at level 4 instead of 6: half the time for 5% more bytes, measured on 80 MB of transcripts.

## 1.80.0 — 2026-12-21

- **A local model known by a codename says whose model it is.** `/agents/models` now carries `family` on a model a local server on the machine runs and describes, the first field of a llama-swap description such as `Qwen4-35B-A3B-Optimus-Crime · qwengine · NVFP4`, so Tailscode shows Qwen's face for a Qwen fine-tune called Optimus Crime instead of only the agent's. Local servers are read for every catalog, not only for an agent pointed at one, at most once a minute.
- **A computer installed without Tailscale shows the code to scan the moment Tailscale is connected.** The installer used to end with an address and a password and ask the person to install Tailscale and then run `pair` themselves. On a person's terminal it now waits up to fifteen minutes for Tailscale to come up, starts the server again when Tailscale was not on the computer at all (a server started without it cannot vouch for the person's own devices, and would turn away the phone the code lets in), and prints the code. Linux is told the one line that installs Tailscale and a Mac where to get the app. Output that is not a terminal ends as before; `BRIDGE_TAILNET_WAIT` sets the wait in seconds, 0 for none.

## 1.79.0 — 2026-12-20

- **The bridge's media caches stay small however long it runs.** Picture previews and the copies converted for Apple's players were pruned once when the bridge started, and a bridge runs for weeks. Each folder is now pruned at most once an hour as it is written to: copies nobody asked for in a week go, then the least recently asked for until previews hold at most 256 MB and converted copies 2 GB.

## 1.78.0 — 2026-12-20

- **What a tool call made is sent with the call, proved on disk.** An agent asked to change a picture would run a command, say it saved the result and never name the file, and the person on a phone saw a sentence and no picture. Each finished call now carries `made`: the pictures, videos and songs its input names (a file tool's path, a command's output, an MCP tool's argument, a relative name read in the folder the call ran in) or its output printed, whose last change (contents, or status for a file moved into place) fell while the call ran, at most eight. An input the command only read is never in it, a file made again belongs to the later call, and a background command's files are read again when its report arrives. The live turn and a transcript read back off disk say the same thing. Tailscode 2.x draws them after the turn's answer.
- **`/files/raw?path=…&fit=N` answers with the picture cut to N pixels on its longer side**: a JPEG, or a HEIC on a Mac and a WebP elsewhere for a picture with an alpha channel, made once with `sips` or ffmpeg and kept for a week. A 1.8 MB screenshot arrives as 70 KB. A picture under 300 KB, a GIF, a machine with neither tool and a picture either fails on are served whole, so asking never costs a picture.

## 1.77.0 — 2026-12-20

- **A working Live Activity is pushed at most once every 30 seconds, at low priority.** Every push wakes the phone's widget extension to draw every presentation of the card again, and a busy turn pushed each change of tool at APNs' high priority: 600 card pushes and 2,806 board pushes in ten busy minutes, which kept the extension running about two hours a day and was the largest drain on the phone's battery. A push that only moves a working card or board on (its tool, its line, its steps, its pulse) now waits until 30 seconds have passed since that card's or board's last push and goes at priority 5, carrying everything that happened meanwhile, so the last of a burst is never left unsaid; the gap stays inside the 45 seconds after which a card reads as quiet. A question or an approval, and a turn going back to work after one, a start, a settle and an end go at once, as before. The same busy ten minutes is now 20 pushes for a card and 20 for a six-row board.

## 1.76.0 — 2026-12-19

- `/status` says how many phones and iPads running the iOS app registered here for pushes in the last 30 days (`phones`), so a desktop app stops offering the phone app to someone who already carries it. Only the iOS app registers, so a desk never counts itself.

## 1.75.0 — 2026-12-19

- **One Live Activity per server: the board.** iOS shows only five Live Activities at a time across every app and starts no more while they stand, so a card per chat runs out of room. A chat registered with `POST /sessions/:id/live-activity/board` becomes a row on its device's board for that server instead of a card of its own: every push composes the board from each row's card in the Agents board's order (waiting on the person, then working, then failed, then done; a row keeps its slot within its band), at most six rows and never over the 4 KB an update may weigh, with rows cut for room named in `hidden` so a client never reads them as read, and a row beside others carrying only its pulse and clock. Updates to one board are gathered for 0.3 s so a burst lands as one push, an ending alerts with `news` naming its row, the board ends itself once its last row leaves, and a turn sent elsewhere starts a board by push-to-start (`attributes-type: BoardActivityAttributes`) and the chats that begin while it is on its way join it. A token that moves or dies moves or drops every row on it. The card route is unchanged, and an app that never calls the board route sees nothing new.
- A read mid-turn (`GET /sessions/:id`) serves the whole turn so far, every chunk and the compaction seam between them, instead of only its latest chunk. A client that missed a compaction finishing on the stream (backgrounded, reconnecting) now finds the seam in its next read and stops showing "compacting" until the turn ends.

## 1.74.1 — 2026-12-18

- A DeepSeek Harness turn or peer run refused for its balance now says "DeepSeek has no balance or plan left for this model." instead of naming the harness: its paired model ids (`["deepseek-official","deepseek-v4-flash"]`) are read for the provider.

## 1.74.0 — 2026-12-18

- **A spent free allowance is its own refusal.** opencode Zen's "Free usage limit reached" was read as an empty balance, and since a balance never marks free models, none of them were marked and the next free pick failed the same way. It now reads as `free`: only that provider's free models wear it ("OpenCode Zen's free models have reached their usage limit."), its paid models stay ready, a free model's answer clears it, and it lapses after an hour. A free allowance and a balance refusal on the same provider stand side by side.
- Built on CodingAgentKit 0.100.0.

## 1.73.0 — 2026-12-18

- **A model's provider saying no is named, not dumped.** A turn or peer run that fails for an empty balance or plan, a rate limit, a missing key, a missing sign-in or a model the agent doesn't run now ends with one plain sentence and when the provider takes requests again ("OpenCode Go has no balance or plan left for this model. It takes requests again in 14 days."), instead of the provider's raw error text.
- `/agents/models` marks every model of that provider with the refusal (`refusal` on each row), so a client can rank it below ready models and warn before a send. A successful turn clears it, a free model neither wears nor clears a balance refusal, and an unconfirmed refusal lapses on its own (a rate limit after 2 minutes, a balance after 6 hours, anything else after a day).
- A peer run asked for a model its agent doesn't run is refused at the start (422) instead of quietly running the agent's default model, and a failed run's card carries the refusal.
- Built on CodingAgentKit 0.99.0.

## 1.72.1 — 2026-12-18

- A queued Claude prompt given its own effort level no longer reads back with an extra `/effort medium` message above it: the level the bridge sets before the prompt is a setting, and the transcript no longer shows it as something the person sent.

## 1.72.0 — 2026-12-18

- **Model peers:** a chat's lead can start other models as peer runs on any bridge on your tailnet. Each send carries the roster the person @-mentioned, and the lead works it through `peer_*` tools over MCP: it starts a run with a task, carries its tree to a worktree on that machine, waits, reads, and applies a Work patch back once the roster's checkers pass. A peer's server answers only leads it granted, and every run is a chat of its own there that names the lead it works for.
- A run shows on the lead's card as it works: its current step appears while its turn still streams, its steps open through the lead's agent route, a machine that stopped answering says since when, and a run that shows nothing new for an hour is stopped. A peer's approvals are held for the person on that card instead of allowed, and ■ on a card stops that one run (`POST /sessions/:id/peers/:run/stop`).
- Stop ends a lead's turn and every peer run it started; `POST /sessions/:id/abort?peers=keep` ends the turn and leaves the runs going. Waiting results reach the lead in whatever turn comes next, a message from the person included. `/status` says `peers 1`.
- A turn fails on its own when an agent's model provider has no sign-in, instead of marking the whole agent signed out.

## 1.71.2 — 2026-12-18

- Composer predictions no longer drop a short answer to the assistant's own question as an echo: "Ship it now" after a reply that asked whether to ship was silenced because most of its words appeared somewhere in the reply. An echo is now judged by the rule the prediction model was measured under (CodingAgentKit 0.97.2), and a reply whose reasoning block never closed stays silent instead of offering its first line of thinking.

## 1.71.1 — 2026-12-16

- Oh My Pi background jobs that finish while a turn is waiting on them no longer stay shown as running after they end, and a bridge update waits for carried background work before restarting instead of ending it.

## 1.71.0 — 2026-12-16

- **Composer predictions:** `POST /sessions/:id/prediction` asks a warm local prediction model — `unrager-4b-gguf` on port 8081 by default — for one ghosted next prompt after a settled turn. Only settled user and assistant words travel (six turns, 6k chars, clipped and secrets redacted); open, waiting or queued turns answer empty, a cold or busy model is never loaded, thinking stays off, and skips, echoes or failures stay silent. Configure with `BRIDGE_PREDICTION_BASE`, `BRIDGE_PREDICTION_MODEL`, `BRIDGE_PREDICTION_API_KEY` and `BRIDGE_PREDICTION_TIMEOUT`.

## 1.70.0 — 2026-12-16

- DeepSeek Harness chats now support Ultracode like opencode and Oh My Pi: the effort ladder offers it on every DeepSeek Harness model, and the bridge launches the harness with system guidance that turns the word into its workflow tool's multi-agent fan-out and subagent calls.

## 1.69.0 — 2026-12-16

- DeepSeek Harness chats now take the title the harness's own model writes, and keep updating it as the conversation moves, instead of staying on the first prompt. Hermes, opencode and every other ACP agent's title also lands when it arrives after the turn has closed, and every rename goes through one title path so the chat list, the chat and the Live Activity agree.

## 1.68.1 — 2026-12-16

- opencode conversations now carry their background shell jobs the same way: the bridge reads opencode's own message store for shells that were moved to the background and the synthetic notice that ends them, reports them as background work while they run, and wakes the agent when one finishes so it verifies the result and reports back, instead of letting the completion turn opencode writes stay invisible.

## 1.68.0 — 2026-12-16

- Background jobs an Oh My Pi conversation leaves running now show as work the chat is still carrying, and the bridge picks the work back up on its own when Oh My Pi's result notice lands: the agent reads the result and reports back without anyone typing anything, and the chat never sits finished while a job it started keeps running. Driven by Oh My Pi's own transcript, not by asking the model to talk.

Each release in a line or two per change, written for the person deciding whether to update. The
app reads this file from the project's head, so what it shows as new is exactly what is listed
here above the version a machine is running.

## 1.67.0 — 2026-12-15

- OpenCode conversations now show what the conversation cost, including DeepSeek and every other model the Claude rate table never knew: the bridge reads OpenCode's own priced ledger, folds subagent sessions into the turns that ran them, counts paid compactions and hidden calls, and reports the same dollars and token tiers OpenCode itself records. Free conversations stay unpriced.

## 1.66.0 — 2026-12-15

- Every model keeps the thinking levels it really takes: an opencode switch that answers with the model before it is asked again instead of discarding the whole catalog's levels, and a machine whose proof predates per-model levels is proved again instead of lending every model its opening model's ladder. A model the walk leaves out is offered none, not another model's.

## 1.65.0 — 2026-12-13

- Each answer now says which effort level it ran at, read from Claude Code's and Oh My Pi's own records, older answers included. Tailscode uses it to show what a turn costs at each level. An older app ignores it.

## 1.64.1 — 2026-12-12

- Fixes a crash the moment a Steam game started: 1.64.0 read the process list in a way that fails in the released build. Update before you play.

## 1.64.0 — 2026-12-12

- Game mode: on a machine with fast and efficient cores, agents now keep to the efficient cores while a game you started from Steam runs, whatever the other core switches say, and go back where they were when it ends. Store games and shortcuts you added both count, and the apps name the game while it runs. It is on unless you turn off "Free my fast cores while I play" under Cores in the apps (`POST /cores/game`).
- While a game runs, being away no longer hands the agents every core, so a game played with a controller is never mistaken for an empty desk.

## 1.63.0 — 2026-12-11

- Tailscode's Clean can now ask the agent itself for shorter replies. The app sends how long you want replies with each message, the server keeps it as the chat's (across restarts) and hands it to Claude Code or the ACP agent after your words on every turn, so words nobody reads are never written. You never see it: every place that reads a prompt back out of a transcript takes it off, and a slash command is handed over exactly as typed. Needs the app's next update; an older app sends none and nothing changes.

## 1.62.0 — 2026-12-11

- Reading a chat on a desktop now clears its number from your iPhone's app icon at once, even while the app is asleep or closed. The push that takes the notification down now carries the icon's number itself, which iOS applies on its own; before, the number stayed until you next opened the app, because iOS often never wakes an app for a silent push. Needs the app's next update, which tells the server what its icon counts.
- A notification about a chat read elsewhere is also taken down when the next notification arrives, if iOS never let the app act on the first word.
- Remembers which notifications each device still shows across a restart, so a chat read just after an update still clears the phone.

## 1.61.0 — 2026-12-11

- A chat that opened a pull request now sits in its own IN REVIEW section of the apps' chat lists until the pull request is merged or closed, and its row shows the pull request's number in a colour that says where it stands: checks running, checks failing or changes asked for, or approved and ready to merge. The server reads which chat ran `gh pr create` from the chat's own record and asks the machine's own `gh` where each pull request stands every few minutes, so a machine without `gh` signed in lists none.

## 1.60.0 — 2026-12-11

- A chat whose work the server ended to keep the machine answering is now pinned to the top of the list, so the place to go on from is where you look first. The notice in the chat says so, and the pin stays until you unpin it.
- Every model now offers the thinking levels it actually takes. One opencode session's levels used to stand for every model that agent fronts, so a model taking low, medium, high, xhigh and max showed the ladder of whichever model the server's proof opened on — max where it takes none, no xhigh where it does — and every level actually sent was quietly coerced to one the model does take. The dial, the filter and the chip on a queued message all read the same list.
- Updating or reinstalling on a Mac no longer raises a new "Background Items Added" notification each time: the installer restarts the server under the login item macOS already lists instead of registering it again.

## 1.59.0 — 2026-12-08

- Uses a fraction of the memory. Chats you are not using stay on disk and load when you open one, so a machine with hundreds of conversations idles at a few hundred megabytes less, often under 200 MB instead of around a gigabyte.
- Starts answering almost at once after a restart: it no longer reads every past conversation before the first request.
- Opening a very long chat no longer makes memory jump by gigabytes for a moment, and memory freed after searches and long chats now goes back to the system.
- Less work while nothing is happening, most noticeably on a Mac.

## 1.58.0 — 2026-12-07

- Finer control over your cores. "Leave my fast cores free" can now lend agents some of your fast cores while you're here, counted from the last one, so the first ones always stay yours. "Use every core while I'm away" offers more times, from 1 minute to 2 hours, and you choose whether locking the screen counts as leaving and whether a film or game keeping the screen awake counts as you being there (on desktops that can tell the two apart).
- Switching these settings now moves only threads the server placed itself, so an affinity something else set on an agent's process is kept.

## 1.57.0 — 2026-12-07

- An opencode workflow or agent no longer looks stalled while it works. opencode holds the turn until its agents finish, so the chat used to say nothing for half an hour and Megatron counted it as silence. The running call now reads out what each agent is doing, one line per agent with the latest to move at the bottom ("live-chat-core: $ swift build"). Megatron's Now line follows it and stops calling the turn silent while its agents move. The call's own answer replaces this the moment it finishes.

## 1.56.1 — 2026-12-07

- An opencode workflow shows its agents again. The agents a workflow fans out now sit on its card in the chat, each under its own name with what it is doing, instead of the card saying "no agents yet" for the whole run. Since the apps began reaching opencode through this server, its workflow agents were listed without the run they belong to, so no app could place them.

## 1.56.0 — 2026-12-07

- Restart now, from the apps: a server can be restarted without waiting for its machine to go quiet, so a machine too busy to ever be idle no longer needs a terminal to restart it. Whatever was running stops and is picked back up by itself once the server is back, with the model told it was cut off and what had landed. Pressed again within half an hour, the turns are left for you to pick up, since that press is most likely getting away from the turns themselves. A restart already waiting for quiet can be told to go now.

## 1.55.1 — 2026-12-07

- A turn the server cut off by stopping, a restart included, now says so in its phone notification and offers Pick it back up, which continues the work where it stood with the model told it was interrupted and what had landed. It used to arrive as a failure whose Try again sent the original prompt again, starting work that may have been half done over from the top. The notice no longer carries that prompt, so an older app opens the chat instead of retrying blind.

## 1.55.0 — 2026-12-06

- A second switch under Leave my fast cores free: Use every core while I'm away. When the desktop says nobody is there, after a time you choose from one minute to an hour, or at once when you lock the screen, agents take every core; the moment you touch a key or the mouse they are back on the efficient ones. A film or a game that keeps the screen awake counts as you being there. It listens to the desktop itself (KDE, GNOME 48 and later, Sway, Hyprland and the rest of Wayland), polls nothing while you are idle, and the apps show it live: when you left, and the fast cores lent to agents.

## 1.54.0 — 2026-12-06

- Agents can leave a hybrid processor's fast cores to you. On a machine with fast and efficient cores (Intel P- and E-cores, Arm big.LITTLE), the apps show every core under a switch, Leave my fast cores free; with it on, the server and everything it runs move to the efficient cores, so a game or an editor keeps the fast ones. Measure times each core alone in about two seconds and says what an efficient core does against a fast one on that machine (65% on an i7-14700K). The switch is the machine's own and survives restarts.
- The server and its agents run at a lower priority (nice 10), so where nothing else ranks them, a program you start yourself gets a busy core first. On an idle machine they run exactly as fast as before.

## 1.53.1 — 2026-12-06

- The watchdog of 1.53.0 now sees a server whose listener answers while nothing behind it runs. It asked the store by crossing into it, and the released build, being optimized, dropped a crossing that touched nothing there, so a store that never ran again still read as well and only a listener that had stopped answering ended the server. The crossing now counts in the store's own state, and `scripts/test-recovery.sh` proves every stage on the release build instead of the debug one, which is how this got out.
- The stacks the watchdog saves name their functions on Linux: the released program is now stripped of its debugging records only, where it used to lose every name and a saved stack was a column of addresses.
- `GET /recovery` says a server is still starting during its first seconds, where it said it never finished.

## 1.53.0 — 2026-12-06

- The server no longer has to be restarted by hand when the machine is clogged. On Linux it now stands in a control group of its own, apart from everything its agents start, so a memory limit or a hundred busy builds slow the work and not the server: with a chat's work 1 GB past its limit and every processor taken twice over, 99 in 100 asks for the chat list were answered within 19 ms where they took 75 ms, and a search took 0.7 s where it took 1.1 s. Each chat's processes are in a group of their own, and `GET /recovery` says what each holds.
- A machine stalling on memory is mended by ending one chat's work instead of everybody's. When the machine has spent a quarter of the time waiting for memory for thirty seconds, the server ends what finished chats left running, then the one chat holding the most, says so in that chat with the numbers, and tells the model at its next message. The limits that used to go on the whole service go on the work alone (`BRIDGE_WORK_MEMORY_HIGH`, `BRIDGE_WORK_MEMORY_MAX`, `BRIDGE_WORK_SWAP_MAX`, `BRIDGE_WORK_CPU`); `BRIDGE_RELIEF=0` turns the ending off.
- A server that has stopped answering ends itself and is started again. It asks its own listener and its own actors every five seconds from a thread that depends on neither; after 90 seconds without an answer (`BRIDGE_WATCHDOG`) it writes down every thread's state and stack, exits, and the turns it cut off are picked back up by the start that follows. systemd's own watchdog, armed by the server, catches a process stopped whole.
- A restart no longer takes eighteen seconds and a kill: with a stream open and a turn running it took 18.1 s on 1.52.6 and 0.01 s now. Asked to stop, the server used to wait on every open stream until systemd killed the service with nothing written; it now writes what it knows, ends the work at once and exits, and the turn that was running reads as interrupted afterwards, as it should.
- Commands a chat runs can be asked to stop again: they inherited the server's ignoring of `SIGTERM`, so `timeout` and `kill` did nothing to them without `-9`.
- A unit installed before this version is given what the server needs in a drop-in beside it (`10-self-recovery.conf`: `Delegate=yes`, `NotifyAccess=main`, `WatchdogSignal=SIGKILL`, `OOMPolicy=continue`), and the server takes one extra start to be under it. A `MemoryHigh=` or `CPUWeight=idle` set on the unit by hand still slows the server too: move it to the settings above. How all of it works: docs/recovery.md.

## 1.52.6 — 2026-12-06

- A chat with opencode no longer reads "Last turn failed" and leaves the working chats while opencode is still at the work. opencode can fail the request that started a turn while the turn itself goes on, most often after a long tool call or a workflow; the server used to end the turn there as failed, and the answer that came later was never shown. The server now asks opencode whether the work is still going, keeps the turn open while it is, and closes it with opencode's own copy of the answer once it is done. A turn that really failed still says so.
- A message queued behind a running opencode turn starts its turn instead of failing with "This conversation is with opencode. Carry it to go on with another." The apps named opencode's model in a way the server took for another agent's.

## 1.52.5 — 2026-12-06

- A background wait that can never end is ended within two minutes instead of holding the chat's background work open for half an hour. An agent waiting for a program with `while pgrep -f '<program>'` always finds its own shell, whose command line carries the pattern, so the wait went on long after the program had finished, until Claude Code's own limit stopped it. Once the pattern has found nothing but the wait itself on two checks a minute apart, the server ends it, says so in the chat, and tells the agent how to write a wait that finds only the program. A wait whose program is still running, or one whose pattern is built while it runs, is never touched.

## 1.52.4 — 2026-12-06

- A Live Activity wears the ultracode rainbow for a turn with opencode or Oh My Pi too. The card this server pushes to a sleeping phone marked ultracode only for Claude Code's turns, so a turn sent at ultracode to a model of another agent drew a plain card while the chat itself was lit.

## 1.52.3 — 2026-12-05

- A machine that has the Codex CLI now says so. Codex speaks to this server through an adapter, and only the adapter was looked for, so a machine where `codex` was installed and signed in listed no Codex at all and a first run on a machine with nothing else ended at "no coding agent yet". `codex` on the PATH now lists Codex as found, the app offers it like any agent it finds, and it runs through the adapter that `npx` fetches.

## 1.52.2 — 2026-12-05

- A chat with opencode or Oh My Pi is listed with the model and the thinking level it runs on. Until now every such chat that nobody had opened through this server was listed as running on "default", so a list of hundreds of chats named no model at all. opencode's chats are read from its own record of its sessions, Oh My Pi's from the transcripts it writes, and a chat with any other agent keeps the model it was opened on.

## 1.52.1 — 2026-12-05

- `~/.claude-bridge/bin/claude-bridge` keeps working on a machine that moved to tailscode-server: the old program name stays as a link to the new one, so `~/.claude-bridge/bin/claude-bridge pair`, the line the installer used to print for showing the code again, still shows it. 1.52.0 took the old name away; a machine it already moved gets the link back the first time 1.52.1 starts.

## 1.52.0 — 2026-12-05

- claude-bridge is now tailscode-server. It hosts Claude Code, opencode, Oh My Pi and every other agent for Tailscode, so it carries the app's name. A machine that updates moves itself the first time it starts: the folder becomes `~/.tailscode-server`, the program `tailscode-server`, and the service `tailscode-server.service` on Linux or `com.guitaripod.tailscode-server` on a Mac. Your chats, settings, password and address stay as they are, and `~/.claude-bridge` stays as a link, so a path you wrote down keeps working. If the server does not come up under its new name, everything is put back as it was and the next update tries again. Drop-ins you added beside the systemd unit move with it, a service you wrote yourself is left alone, and the settings keep their `BRIDGE_` names. Anything of yours that names the service (`systemctl --user restart claude-bridge`) needs the new name.
- On a Mac, macOS asks once more for the privacy permissions it had given the old name (Documents, Desktop, Full Disk Access), because the program has a new place. Answer on the Mac the next time an agent reaches into one of those folders.
- The install command is now `curl -fsSL https://raw.githubusercontent.com/guitaripod/tailscode-server/master/install.sh | bash`. The old address keeps working.

## 1.51.0 — 2026-12-05

- One server is left running on a machine that moved here. Once Tailscode has moved opencode's or Oh My Pi's chats onto this bridge, it asks the bridge to turn the agent's old server off, and the bridge stops `opencode serve` or omp-bridge and keeps it from starting again. A server in the middle of a turn is not cut off: the bridge asks it first, leaves it up while it is busy, and turns it off by itself as soon as the turn is over, across a restart of its own too. Nothing is deleted: the service files, the settings and omp-bridge's state stay, and enabling the service again brings it back. An opencode service nothing says was set up for Tailscode is left alone, and the bridge refuses while it does not host the agent itself.
- A second phone or computer gets in without a trip to the machine. Where this bridge wants a password a device does not hold, the device can prove itself with the password it already holds for the old server on that machine, and is given the bridge's. A wrong password is refused, and five wrong tries close that door for ten minutes.

## 1.50.0 — 2026-12-04

- The subagents opencode starts stay inside the chat that started them. opencode keeps every subagent as a session of its own and lists them next to your chats, so two thirds of a busy machine's opencode list was not chats at all. They are off the list now, and the chat that started one shows it as a subagent: what it was asked, whether it is still at work, and its own messages when you open it.
- A new name for an opencode chat reaches opencode. Rename the chat in Tailscode and opencode's own screens show the same name. A name given while a turn runs is written once the turn ends, so it does not race the name opencode gives the chat itself.
- The Live Activity says a chat needs you while opencode or Oh My Pi waits for your leave. Before, the card kept saying the turn was at work while it stood still on a permission card.

## 1.49.0 — 2026-12-04

- An opencode chat can be wound back. Pick one of your own messages and the bridge sets it and everything after it aside and has opencode put the files it changed since back as they were, the way opencode's own undo does. Nothing is lost yet: Restore brings the messages and the files back, and your next message makes it final, at which point opencode forgets what was set aside. A second undo further back replaces the first, a message sent while opencode is still putting files back waits and then starts, and an undo you make final or take back in opencode's own terminal is followed here. It shows in the Tailscode builds that follow this release, on chats with an agent that keeps snapshots (opencode today); a chat with Claude Code or Oh My Pi says nothing of it.

## 1.48.0 — 2026-12-04

- A machine that ran omp-bridge keeps what omp-bridge knew. Add Oh My Pi here and every chat is listed as you left it: under the name it had (the transcripts hold none), with its pin, bookmark, archive and read mark, and the chats you deleted stay gone, which Oh My Pi itself never forgets. What is taken over is kept by this bridge, so removing omp-bridge later changes nothing. A mark made here since wins over an older one from there, and omp-bridge can keep running beside this bridge for a device that still talks to it. `GET /agents/:id/former-ids` answers which conversation each of omp-bridge's own chat ids was.
- A machine without Claude Code is a machine like any other. A chat that names no model starts on the first agent that is ready (opencode, Oh My Pi or any other), `GET /status` says `claudeInstalled: false` and names that agent's model, and the installer no longer asks for Claude Code when another agent is on the computer.
- A session Oh My Pi named itself goes by that name.

## 1.47.0 — 2026-12-04

- A chat with opencode or Oh My Pi shows how full its context is and what it has cost. The agent's own count is kept on the conversation after every turn, and the context reading answers it, so the ring and the cost stop being empty for these chats.
- Compacting an agent's chat shows. `/compact` in an opencode chat, or a compaction the agent starts by itself, now puts up the same "Compacting…" card and leaves the same seam in the conversation as a Claude Code compaction, with the summary opencode wrote.

## 1.46.0 — 2026-12-04

- An agent's question is a question card. When opencode, Oh My Pi or any other agent asks you something in the middle of its work, the chat now shows the same card a Claude Code question gets, the turn stops there, and your phone says a question is waiting. Pick an answer or type one and the agent carries on with the work it was doing. Before, the bridge never told an agent it could ask, so opencode's question tool failed and the agent guessed. This works in the Tailscode you have today.
- opencode asks before it does what your rules say needs asking. A command or an edit that opencode wants leave for is held on a card with allow once, always allow and reject, instead of being let through. It shows in the Tailscode builds that follow this release; in older apps, and for Oh My Pi, which asks before every single command, the bridge keeps giving leave as before so that no turn is left waiting on a card nobody can see.
- Tool cards of an agent's turn show what the tool was given. opencode announces a call before it knows its input, and the card stayed empty: a Write with no path, an Edit with no change. The input is now added as soon as the agent sends it.
- What a subagent says no longer runs into its parent's answer. Its work is the one Agent card in the conversation that started it.
- Plan and build. The ways of working an agent offers are listed with the agent, and a message can move its conversation to one; a mode the agent moves to itself, as opencode does when a plan is approved, is kept. The slash commands an agent takes are listed too (`GET /agents/:id/commands`). Both show in the Tailscode builds that follow this release.
- opencode is spelled the way it spells itself, in lower case.

## 1.45.0 — 2026-12-04

- The bridge can show the chats your other agents already hold. Every conversation you had with opencode or Oh My Pi, in a terminal or in another app, can now appear in the bridge's own list beside your Claude Code chats, under the id its agent gave it, and be opened, continued, forked and deleted from there; a turn you take in the terminal shows up in the app and the other way round, because both carry on the agent's one session. This is the groundwork for Tailscode needing one server on a machine instead of one per agent. Nothing changes for the Tailscode you have today: the bridge shows these chats only to an app that asks for them, and the builds that ask follow this release.
- Oh My Pi can be added as an agent. When `omp` is installed on the machine it is listed under Agents like Hermes or Antigravity, and a chat with it runs through the bridge.
- Reading an Oh My Pi chat never changes it. Its history is read from the transcript Oh My Pi writes, so a chat keeps its real times, models and costs, shows everything said before a compaction, and is dated by when somebody last spoke in it and not by when a program last opened it.
- A chat whose folder has since been deleted can still be continued. Its agent now starts in your home folder instead of failing to start.
- The session an agent is tested with when you add it is deleted again where the agent can, so those tests stop piling up as empty chats in the agent's own list.

## 1.44.0 — 2026-12-04

- A chat you read on one device is read on all of them, opencode chats included. opencode keeps no record of what you have read, so an opencode chat read on your phone showed as unread on your Mac the next time it opened. The bridge on the same machine now keeps that record for its opencode chats too, and every Tailscode asks it. It shows in the Tailscode builds that follow this release; older apps never ask.

## 1.43.2 — 2026-12-03

- A reply you are meant to send on — an email, a message, a post — comes as one fenced block with a copy button, instead of a quote whose `>` marks you strip by hand before it is fit to send.

## 1.43.1 — 2026-11-29

- "Compacting…" no longer stays on screen for the rest of a turn that did not compact. Claude Code now writes a summary in the background and, partway through a turn, can announce it is compacting while it waits for that summary, then carry on without using it. The bridge took that announcement for a compaction and never heard it end, so the card and its clock kept running until the turn finished. The moment Claude Code goes back to work, the compaction is over.

## 1.43.0 — 2026-11-29

- The repository says whose each uncommitted change is. When several chats share one checkout, `GET /git` now names, for every changed file it can, the chat that wrote it and whether that chat is working right now, so Tailscode can show this chat's changes apart from another chat's before anyone commits. It is read from the transcripts on the machine: a chat's file edit of that very file, or the only chat whose shell command named the file while it was being written. A file written by a person, a build or an agent this bridge does not host is reported as not traced rather than guessed. Nothing is written into the repository.
- Finding which chat made a commit answers in a second after a restart instead of ten, and the bridge reads its transcripts' list about fifty times faster on Linux, which every look at what shipped and every repository read now does every few seconds.

## 1.42.1 — 2026-11-29

- A chat can be found by what it shipped: `GET /work` answers every commit this machine's conversations made, each with the conversation that made it, the files it changed, whether a remote has it and the tag it shipped in. Nothing is written into a repository to know this. The bridge reads the commands each conversation ran from the transcripts already on disk and joins them to the commits its repositories hold, by the commit's subject and its time, so it works for history from before this release and for commits made quietly. The first read of a machine's history takes about ten seconds in the background at start; after that an answer takes a few hundredths of a second. It shows in the Tailscode builds that follow this release; older apps never ask.

## 1.41.1 — 2026-11-29

- Stop stops a turn the agent started on its own. When background work finishes, Claude Code carries on by itself, and pressing Stop in that turn used to say it had stopped while the agent kept going. Now it is interrupted like any other turn.

## 1.41.0 — 2026-11-28

- Google Antigravity, from any Tailscode: the machine's Agents list now offers it by name. It uses the `agy` already on the machine when there is one (1.5.0 or newer, the first that speaks ACP; an older copy is passed over), and otherwise adding it downloads Google's CLI from its own releases, checked against the digest published beside it. You sign in from your phone: the machine runs Antigravity's own paste-a-code sign-in, hands you the link and takes the code back. A Gemini API key works as the other way in.
- An Antigravity chat reads like any other: its commands, edits and web searches are drawn as what they are with a command's own output, its checklist of steps is the task board, a question it asks you is a card you answer with a tap (and the chat reads as waiting on you until you do), each model offers the thinking levels it really takes, and a file it names by its path shows in the chat. When its model refuses a request, out of quota or with a key that no longer works, the turn fails with the service's own message instead of ending as an answer. If it turns out to be signed out mid-conversation, the turn says so, the agent reads as needing sign-in, and the conversation picks up where it was once you have signed in.
- Signing in to any agent from another device works where it did not: the machine now tells agents it can run a terminal sign-in (so they offer the kind a phone can finish) and runs it as the agent's own command, which is also what Hermes's setup needed. A sign-in's long link is shown as its site, with the button still opening the whole link.
- An agent download carries on when the device that asked gives up waiting, and asking again waits for the same download. An agent process whose conversation could not be opened is no longer left running, and agents that can pick a conversation back up are kept warm four at a time rather than all for half an hour.

## 1.40.1 — 2026-11-27

- A chat whose turn ended while a background agent it launched kept working no longer reads as running until that agent finishes: the agent's own lines no longer open a turn in the parent, so a message you send goes straight to Claude instead of waiting behind the agent.

## 1.40.0 — 2026-11-27

- A WebM, a Matroska or an Ogg an agent names now plays on an iPhone, an iPad and a Mac: asked for a copy Apple's players read, the bridge converts the file once with ffmpeg (H.264 and AAC, or AAC for a song) and keeps the copy for a week; without ffmpeg it says so and the app says the file cannot play there.
- A conversation started from a Tailscode that shows the files a reply names begins with a note telling Claude to write a picture's, a video's or a song's absolute path to show it; conversations started from older apps keep the note that says to open a picture with Read.

## 1.39.0 — 2026-11-27

- A video or a song an agent names plays in Tailscode: `/files/raw` now answers byte ranges, and `POST /files/ticket` hands a player a link to that one file that needs no password, good for as long as it is being watched (six idle hours, forgotten on restart). A plain read keeps its size cap. The note Claude starts with now says that writing a video's or a song's absolute path shows it as a player. It shows in the Tailscode builds that follow this release; older apps never ask.

## 1.38.1 — 2026-11-21

- Experts are now called Masters, as in Tailscode: the brief a task starts with and the bridge's own messages about them say master. Nothing you saved moves or is renamed, and every Tailscode that says Experts keeps working.

## 1.38.0 — 2026-11-21

- A terminal on this machine, from any Tailscode: the bridge now opens your login shell on a pseudo-terminal of its own, in the folder the chat works in, and keeps it. Close the app, lose the connection or pick up another device and the same shell is there with its folder, its scrollback and whatever was running. That is also what gives the App Store's Mac build and the phone a terminal, since they cannot start a shell of their own. A split aimed at the terminal now starts its chat on this machine in the folder the shell stands in. A command running in a terminal holds a restart or an update the way a running turn does; a shell left idle at its prompt with nobody reading is closed after twelve hours. It is the same reach the bridge already gives, behind the same password or tailnet identity. It shows in the Tailscode builds that follow this release; older apps never ask.

## 1.37.2 — 2026-11-20

- A task you went on with after its debrief is debriefed again when you finish it, and the notebook changes you had not yet decided are carried into the new debrief instead of being lost or blocking it.

## 1.37.1 — 2026-11-20

- Builds on the Linux release image: the spawn extensions an expert's commands use are found when the bridge runs, so 1.37.0, which never published, ships as this release.

## 1.37.0 — 2026-11-20 (not published)

- Experts: a machine now keeps standing roles you give work to. Each task is a fresh conversation that starts with the expert's brief — its charter, the skills it loads first, its notebook, its latest journal entries, the devices it works with as the machine just found them (connected, locked, or held by another task) and any guard that is failing — so nothing depends on one long chat surviving. Finishing a task, or starting the expert's next one, writes a journal entry and proposes notebook changes that you accept or skip in Tailscode; nothing is written until you do, and a retired note keeps its reason. A notebook can be a memory folder you already keep, and guards are commands that must keep passing, checked on their own clock. The next Tailscode release on every platform shows them.

## 1.36.0 — 2026-11-20

- Claude is told that Tailscode now shows only the pictures it names: a screenshot it reads to check its own work stays out of your chat, and one it wants you to see it reads and names by its file. Takes effect in new chats and after a chat compacts.

## 1.35.0 — 2026-11-16

- A background command or agent finishing no longer reads as something you typed. The bridge now says the line is the harness's own, and Tailscode 1.84 draws it as a quiet note between turns ("Background command finished: …") instead of a prompt in your voice. Older apps get the same sentence they always did.

## 1.34.0 — 2026-11-16

- A notification about a chat you have since read comes down by itself: read it at your computer (or anywhere) and this bridge tells every phone still showing its alert to take it away, and ends its finished Live Activity.

## 1.33.1 — 2026-11-16

- A Live Activity keeps up with a chat past its first turn: a message you queued while the agent was working used to start its turn before the card heard the previous one end, so the card settled on "finished" and stayed there while the new turn ran. The card now always hears a turn end before the next one begins, and comes back for it.

## 1.33.0 — 2026-11-16

- Notices the phone raises itself (opencode, Oh My Pi) follow you too: while you're at your computer the phone hands them to this bridge, which sends them through Apple's push once you leave, unless you opened the chat at the computer meanwhile.
- A restart never lets a held notice out while you're still at your desk, a look at a chat is dated to when it happened, and a quiet phone's Live Activity ends without opening the island even when this bridge cannot start its cards.

## 1.32.0 — 2026-11-16

- Your phone stays quiet while you're at your computer: a desktop Tailscode tells this bridge whether you're in front of it, and a phone that asked to be quiet there has its notices held, gets no new Live Activity and no island opening at the ending; once you've been away for the time it chose, or lock the screen, it gets every held notice you have not already read.

## 1.31.0 — 2026-11-16

- A phone learns that this bridge starts its Live Activities: registering a device now answers whether the bridge took its start token, so a phone hands the token over again to a bridge that updated since it last registered, without being relaunched.

## 1.30.0 — 2026-11-16

- A turn you start anywhere gets a Live Activity on your phone. A message sent from a desktop, drained from a queue, run on a schedule or begun by Claude Code itself starts a card on every phone and tablet that follows turns started elsewhere, a few seconds in, even while the phone is locked, as the Tailscode build that follows this release asks; the card is then kept current like one the phone opened itself. Muted chats and phones that turned it off get none, and a phone that already has the card is never given a second.
- A conversation followed on two devices keeps both cards current, each opening its island at the ending the way that device chose.

## 1.29.0 — 2026-11-16

- A Live Activity the bridge pushes to a locked phone shows the whole tile, as the app's Agents wall does: the agent's latest steps in plain words, its plan, the files and lines it changed, the last minute of its pulse, the model answering, ultracode, and the question it stopped on; once the turn ends, what the agent said last. Only facts travel, so the phone writes the words in its own language.
- A card whose agent has gone quiet for 45 seconds says so on the Lock Screen, counting how long, instead of looking busy.
- When a turn ends the Dynamic Island can open on how it ended, silently or with a sound, as chosen in the Tailscode build that follows this release; older apps ask for nothing and their cards settle in place as before.

## 1.28.1 — 2026-11-15

- The quick calls that name your conversations no longer flash up in the session list as conversations of their own while they run: they save no session at all.

## 1.28.0 — 2026-11-15

- Claude knows its replies are read in Tailscode. Every new chat starts with a short fixed note, added after Claude Code's own instructions rather than in place of them, saying you may be away from the machine, which Markdown the app shows and that pictures written as Markdown, HTML, Mermaid and LaTeX show as text, that it can show you an image by opening it, and that notifications show only its first sentence or two, so it leads with the outcome. A chat that already exists picks it up at its next compaction. `BRIDGE_CLIENT_NOTE=0` turns it off.

## 1.27.0 — 2026-11-15

- Claude's usage is reported the way Anthropic's limiter sees it. The usage page rounds to whole percents, so a week at 99.5 % read as used up for the half hour it went on answering; the bridge now takes the exact figure and Anthropic's own verdict from the last reply a chat got, so the apps say used up when requests are actually refused, and not before.
- A week that has reset no longer reads as used up until the next check: a reading taken before a reset is read again right after it, even while the bridge is waiting out failed reads, and a reading served from the cache says it is cached and shows a reset week as reset.
- The weekly reset time is shown as exact rather than "about", since Anthropic states it.

## 1.26.0 — 2026-11-15

- A chat that finished while you were away says what the agent said. The list of chats now carries the opening of the last answer for each chat you have not read yet, so the app can show it under the chat's name instead of the word "Finished". It shows in the Tailscode builds that follow this release; older apps ignore it.

## 1.25.0 — 2026-11-14

- Stop works when pressed right after sending. A stop in the second or two while Claude was still starting was lost, and the message ran to its end; now the turn is stopped before the message reaches Claude.
- A message sent within ten seconds of pressing Stop is no longer killed by that stop. The stop's timer ended whatever turn was running when it fired, so the next turn died ten seconds in with a cut-off answer.
- Deleting a chat while it is working no longer leaves the machine thinking a turn is still running. That kept the machine from ever counting as quiet, so a waiting update never installed, and the chat's uploaded pictures and files are now deleted with it.
- Stop works on a turn the bridge kept running across its own restart, and a message you sent while that turn ran goes once it finishes instead of waiting for the next one.
- The bridge no longer hangs waiting for a program that has already finished. Starting several at once could hand one program another's exit signal, so the bridge waited for good, and a fake engine in the test suite hung about one run in six; programs are now started one at a time, and every one is let go once it exits.
- An idle bridge spends about a quarter of the CPU it did: checking which conversations changed now reads each file's date directly, and the look at running processes skips the ones that cannot be Claude.
- A store or conversation file this bridge cannot read is kept aside as `*.unreadable-*.json` instead of being overwritten with nothing, and a restart no longer rewrites every conversation file.
- Security: a diff request can no longer be turned into a command that empties a file, the file browser no longer hangs on a named pipe or streams /dev/zero, and the password is compared in constant time.
- A single failed look at Tailscale no longer locks every device on your tailnet out for ten minutes; it is tried again five seconds later.
- A chat's title run that outlives its minute is killed rather than left holding the chat's titling for good, and turning automatic updates on or off with a malformed request answers 400 instead of an error.

## 1.24.0 — 2026-11-13

- Each workflow agent now says which run fanned it out (`runID` on `GET /sessions/:id/agents`, the same id the Workflow call answers with), so Tailscode puts every agent on the card of the workflow that ran it. A chat that ran several workflows showed nearly all of their agents on the newest card, 1,816 in one, while the runs that did the work said no agents had appeared yet.

## 1.23.0 — 2026-11-09

- A long conversation from before chapters gets them too. The first time a chat with six or more of your messages is opened, the bridge splits its history into chapters once, with a line on what each one came to, and every device showing it updates. A chat that already has chapters keeps its own.

## 1.22.0 — 2026-11-09

- A long conversation keeps its chapters. Each time the topic moves on, the bridge now opens a new chapter at the message where the new work began, instead of only overwriting the title, and once a chapter closes it writes one sentence saying what that stretch did. Tailscode shows them as headings in the chat and as a list you can jump from. A reworded title for the same work renames the chapter rather than starting another.
- A rename you give a chat sticks, and its chapters still follow the topic underneath it.
- A failed title check is tried again at the next message instead of being taken as "keep", and two checks never race each other.
- A chat with an agent that names its own conversation is no longer renamed back and forth by the bridge every turn.
- A fork carries the chapters it was cut from and takes its first title from where its own part began.

## 1.21.1 — 2026-11-08

- A message sent while a chat's background work runs is taken again. Once a turn that left a workflow, a subagent or a background command running had been over for 45 seconds, every message to that chat was refused with "This session is running on the server right now" until the work finished, because what the work's agents wrote was taken for somebody else working in the chat. While the bridge's own Claude process carries the work, and for 45 seconds after it ends, its agents' writes are known as the bridge's own; a chat whose conversation a terminal is writing is still refused.
- The usage card names the 20× Max account Ultra and the 5× one Max, with no multiplier beside either.

## 1.21.0 — 2026-11-06

- A push says the work is done when the work is done, not when a turn is. A turn that leaves a background command, a subagent or a workflow running, that a queued message follows, or that Claude follows on its own once that work finishes is one stretch of work, and the phone hears about it once, ten seconds after nothing is running, carried or queued any more, with how long the whole stretch took and every tool it ran. A turn that stops to ask still pushes at once.
- Each phone decides what it hears. A device registers its rules with its token (finished work when it is done, every turn, only failures or never; only for work longer than a minimum; approvals and questions on or off; muted chats), and the bridge applies them per device. A phone that registered before the rules existed gets the default, finished work when it is done.
- `GET /sessions/:id/wait?until=settled` holds the phone's background wait until the work settles and answers `settled: true` for the whole stretch; `/status` says `turnWait: 2`.

## 1.20.1 — 2026-11-06

- The Mac build no longer crashes when a request's body (a message, a queued message, a rename) reaches it after its headers, as it often does from a phone on a cellular network: since 1.18.0 the Mac bridge died on them ("The network connection was lost" in the app) and launchd restarted it, over and over. The code was right; the Swift 6.3 compiler of Xcode 26 miscompiled the wait for the body (swiftlang/swift#84793). Releases for the Mac are now built with Xcode 27, and every release is started and sent a late body before it is published.

## 1.20.0 — 2026-11-04

- Hosts DeepSeek Harness, DeepSeek's open-source coding agent: its own `dsh` when it is on PATH, otherwise `npx @deepseek-ai/dsh --profile acp` with nothing installed, and a DeepSeek API key kept on the machine like any other agent's. Its models (DeepSeek V4 Flash and Pro, and any provider set up in dsh) and reasoning levels come from its own session. The ACP registry does not carry it, so an agent the bridge knows that the registry lacks is now listed wherever its runtime is, ready to add from the app.
- An agent's tool call that has no ACP kind but is named for a Claude Code tool (`bash`, `write`, `edit`, `grep`, `todo_write`, …) is drawn as that tool: DeepSeek Harness's shell commands, file writes and edits, searches and task lists show as Bash, Write, Edit, Grep and the task board instead of bare names.
- A message queued behind an agent's turn now reaches the agent when that turn ends. Until now ending the turn closed the queued one before it was sent, leaving an empty answer.

## 1.19.0 — 2026-11-04

- `GET /sessions/:id/context` answers what fills a conversation's context window as Claude Code itself counts it: the system prompt, tools, memory files, skills, agents, the messages split by kind, the buffer held back for auto-compaction, the window and where auto-compaction starts. It asks the process holding the conversation, or one started on its transcript, so it costs no turn and no request to the model; the app's Range sheet shows it as measured rather than estimated.
- The session store is split: `sessions.json` is an index of every conversation without its messages, and each conversation's messages live in `conversations/<id>.json`, written only when they change. On a machine with 618 conversations the index is 216 KB instead of 243 MB and a turn's end writes in 17 ms instead of a second. The first start splits the old file on its own. A bridge older than 1.19.0 started on the split store shows conversations without their messages until it is updated again; nothing is lost.

## 1.18.0 — 2026-11-04

- Answers that are whole documents — a transcript, the session list, analytics — go out gzipped to any client that asks, which every app does on its own: a long conversation that was 6.2 MB on the wire is 1.5, the list 42 KB instead of 184. Event streams are never compressed.
- `GET /sessions` is tagged like a transcript, so a client holding the list it last read is answered 304.
- A turn waiting on Anthropic between attempts says so: a `retry` frame with the attempt, the reason, the HTTP status and when it tries next, closed by the next answer or the end of the turn, and `GET /sessions/:id` carries the wait a turn is in. Until now a turn retrying an overloaded model for minutes looked like one thinking hard.
- `/status` reports `"detail": 1`: the session read answers the goal, the cut-off turn and the provider wait as the whole word on each, so an app refreshing a conversation asks for none of them separately.
- A failed turn's push no longer says "Done in …" on a phone whose notification extension leaves the alert as sent.
- Live answers no longer stall for a second whenever a turn anywhere on the machine ends. The session store, every conversation with its messages, was re-encoded whole on the store's actor at each settle; it is now written off the actor, re-encoding only the conversations that changed, in the same format.

## 1.17.0 — 2026-11-03

- Hosts any agent that speaks the Agent Client Protocol beside Claude Code — Hermes, Gemini CLI, Codex, goose, Kimi CLI, Qwen Code, GitHub Copilot and the rest of the ACP registry — on the same port and in the same session list, with nothing else to install or pair. An agent is found on PATH, run through npx or uvx, or downloaded from the registry and checked against its sha256; it is ready only once it has answered a real session. `GET /agents`, `/agents/registry`, `/agents/models`, and presses to add, prove, install, give a brain, keep a key and sign in.
- Gives Hermes a brain with one press: any model server already on the machine (llama-swap, ollama, LM Studio, vLLM), named the way the server names its models, or a provider key kept on the machine in a 0600 file.
- Keeps schedules on the machine, so a question asked every morning is asked whether or not any app is open: `GET/POST /schedules`, `PATCH/DELETE /schedules/:id`, `POST /schedules/:id/run`. Runs go into one conversation that remembers by default, a run with nothing new stays quiet (no push, not unread) while a failure always speaks, and a machine that was off asks once for what it owed and records how many times it missed.
- `/status` reports `agents` and `schedules`, and `/stream` carries a `machine` frame when either changes.

## 1.16.0 — 2026-10-23

- A message queued behind a running turn now lives on the bridge, so every device on the conversation shows the same queue and can edit or cancel it, instead of the phone that queued it being the only one to know. `GET /sessions/:id/queue` reads it; `POST /sessions/:id/queue` adds an item under the client's own id (idempotent, and started at once when nothing is running), `PATCH` and `DELETE /sessions/:id/queue/:qid` change or cancel one that has not started (`409 already_started` once it has), and `POST /sessions/:id/queue/resume` lets a paused queue run. Every change is a `queue` event carrying the whole queue, `GET /sessions/:id` carries `queue` and `queuePaused`, and `/status` reports `"queue": 1` so an app can tell a bridge that holds one.
- A queued message is not in the conversation until it starts: its user message is written when its turn begins, not when it was queued. The bridge starts the next one when a turn closes, a compaction included.
- Stop pauses the queue instead of throwing it away, and a new message, an enqueue or Resume lets it run again. A queue survives a restart, attachments included, and comes back paused so nothing runs unattended after a crash.
- An older app sending while a turn runs still works: its message joins the queue like any other, so a newer app sees it.

## 1.15.4 — 2026-10-23

- A compaction is announced once and always closed, so a chat no longer shows it compacting until the app is restarted. The CLI repeats its compacting status while an automatic compaction writes its summary, and only the first of them now starts one. The result and the boundary record are one seam in either order, a failed result is a failure rather than a seam, and a turn that ends on a compaction the CLI never finished (a process that died, a stop) now says so.
- opencode Go's usage card reads the account's own status: the plan, the real dollar ceilings and both ends of every window, with the reason in one place when it cannot answer. A cache from the estimate era is never served as current data, and two machines on one account fold into one card.

## 1.15.3 — 2026-10-21

- Installing over a bridge that launchd already starts now leaves one running. Waiting for the job to come back after `bootout` also matched the job that was still on its way out, so the installer returned as though it had loaded the new one and the job then disappeared, leaving the machine with no bridge at all. It now waits for the old job to be gone before loading the plist, and asks again until launchd takes it.

## 1.15.2 — 2026-10-21

- Installing a release over a bridge that systemd already runs now restarts it into the new program. `systemctl enable --now` does nothing to a unit that is already active, so the archive landed in `~/.claude-bridge/bin` while the old program went on serving and `--version` still answered with the one it replaced; the installer enables the unit and then restarts it, which starts a stopped one just as well.

## 1.15.1 — 2026-10-20

- Installing over a bridge that a launchd job already starts no longer leaves the machine without one. `bootout` answers before the job is actually gone, so the `bootstrap` straight behind it was refused with "Input/output error" and the installer stopped there — job unloaded, program no longer running; it now keeps asking for a few seconds instead of taking the first refusal as the answer.

## 1.15.0 — 2026-10-20

- A turn's push now says what happened, not only that it did. Beside the English alert it carries a `notice`: how long the turn took, how many tools it ran, how many lines it added and removed, the first of what it answered, the question it stopped on with its options, or the error and the prompt that failed. The phone writes the sentences in its own language from those facts and draws the buttons, a reply field and a long look from them. The alert also names its `category`, `relevance-score` and `target-content-id`, and a question is marked time sensitive. A phone that does not read the notice shows the same alert as before. The whole body stays under 3,800 bytes: the answer is shortened first, then the prompt, then the options' reasons.

- opencode Go usage is read from the account's own status instead of guessed from this machine's database. The card now carries the plan (Go or Go Plus), the real dollar ceilings and the exact start and reset of each window, and the 5-hour window is named as a session rather than a rolling window. A reading that cannot be taken is the last good one marked cached, or the server's reason with a short code; no zero estimate is invented. The snapshot names the account, so two machines signed into one Go account fold into one card and a machine that failed is named rather than becoming part of the live provenance. The `BRIDGE_OPENCODE_DB` and `BRIDGE_OPENCODE_GO_LIMITS` settings are gone.
- Quota timestamps are read and written by value styles rather than Foundation's shared formatter, so two quota routes asked at once cannot crash the bridge on Linux.
- Installing no longer needs Swift or git. The installer downloads a prebuilt program for the machine (Linux x86_64 and aarch64, macOS on Apple silicon), checks its SHA-256 and starts it, in seconds instead of a long build. It builds from source only when there is no program for the machine, the download fails or does not check out, or `--from-source` asks, and then says why in one sentence and where to get Swift if it is missing.
- The installer looks at the machine first and says in plain words whether Tailscale is installed and signed in and whether Claude Code is installed and signed in, carries on either way, and ends with what is actually left to do. `--no-service` installs everything except the service. The bridge answers `--version`, and refuses an argument it does not know rather than starting a second server.
- A machine installed from the prebuilt release now updates itself from Tailscode like any other. It looks for a newer release by reading the release's version pointer (one conditional request at most every five minutes, tolerant of being offline), tells the app what is new from that release's changelog, and runs the installer it kept from its own archive, which refuses any download whose checksum does not match and leaves the running program alone when one does not. Everything the app reads keeps its shape; the quiet wait before a restart, the job steps and the unattended policy are the ones a source install has.
- `claude-bridge pair` prints the link and the QR code Tailscode scans to find this machine, and the installer ends with it. It names the machine by its Tailscale name (or address) and says plainly when it is not on a tailnet; the password goes into the link only when the machine does not trust its tailnet. `--link-only` and `--json` are for scripts.
- Release archives now carry the installer they were made with, and each release publishes `CHANGELOG-<version>.md` beside them.
- The installer's time limit on the programs it asks things of no longer leaves a sleeping timer behind for the rest of the limit.

## 1.14.0 — 2026-10-10

- The bridge now keeps what a person decides about each conversation — saved, pinned, archived and when it was last read — so every device reads the same answer from the machine that holds the chat. `PATCH /sessions/:id` takes `pinned`, `archived` and `read` (`seen` or `unread`) beside `saved`, each stamped with when the person decided so a phone that was offline cannot overrule a later choice, and every conversation in a listing or a live `list.upsert` carries them. `/status` reports `marks` so a client can tell a bridge that holds them from one that does not.

## 1.13.2 — 2026-10-10

- A phone that comes back after a long absence is no longer replayed the whole of what happened meanwhile. A client more than a thousand frames behind is told its window is gone and joins at the present, so it reads the conversation once instead of watching hours of text deltas and list moves arrive one at a time.

## 1.13.1 — 2026-09-27

- The Live Activity stops saying a tool is running once it has finished: between tools the card reads *Thinking…* again, keeping the last tool as context, where it used to say *Running Bash* for as long as the model thought about what to do next.
- A finished turn's card leaves the Dynamic Island on time again. Starting a Live Activity for one chat made the phone hand over every other card's address, and the bridge took that for a new turn, forgot the card had settled, and never took it off the island; the phone could show *Done* there for hours.
- A turn somebody stopped takes its card down at once instead of leaving *Cancelled* on the Lock Screen for an hour.

## 1.13.0 — 2026-09-25

- A new route, `GET /sessions/:id/wait`, answers only once a turn ends or stops to ask you something — a background URLSession can hold it while the app is closed and be woken by the answer, with nothing passing through Midgar or Apple. `/status` reports `turnWait` so a client can tell a bridge too old for the route from a session it does not know.
- `POST /push/device` now says whether this bridge actually holds an APNs key (`delivers`), so a client can tell a real push from one an old bridge only pretended to accept.
- A turn stopped or failed right before a restart (a self-update's `exit(0)`, say) now settles as `cancelled`/`failed` on `/wait` rather than a plain `finished`: the stop and the failure are now written to the turn's journal record as they happen, not just held in memory.

## 1.12.1 — 2026-09-25

- The bridge no longer grows by gigabytes a day until Linux kills it, taking every running chat with it. Checking which chats a live Claude process still serves leaked a little memory for every kernel thread on the machine, every two seconds, and a busy day added up to 15 GB.
- A client that drops its live connection no longer leaves the bridge holding a dead subscriber and re-reading that chat's transcript every second for the rest of its life.

## 1.12.0 — 2026-09-24

- On a Mac, Tailscode can tell whether the bridge has Full Disk Access and walk you through giving it: one press opens System Settings at the right list on the Mac with the bridge shown in Finder beside it, and the app notices the moment the switch is on. Without it, macOS stops an agent at a permission dialog on a screen nobody is watching.

## 1.11.3 — 2026-09-24

- On a Mac, 1.11.2's signed build was removed by macOS as malware ("Malware Blocked and Moved to Trash") and refused at every launch after. Builds are signed ad hoc again, under a requirement that names the bridge rather than the exact build, so privacy permissions still carry over between updates without a certificate.

## 1.11.2 — 2026-09-24

- On a Mac, the bridge stops asking for its privacy permissions again after every update: each build is now signed with a certificate from the Mac's keychain, so a permission given once carries over to later builds. The first update after this one asks one last time. A Mac with no signing certificate keeps asking, and the update log says so.

## 1.11.1 — 2026-09-24

- Pressing Restart on a bridge with a newer build waiting no longer gets refused with "already running the build in its checkout" when that build landed soon after the bridge started.
- A restart takes seconds rather than a minute and a half: helper processes that ignore the stop signal are ended after 15 seconds instead of 90. Existing installs pick this up the next time the installer writes the service.

## 1.11.0 - 2026-09-23

- Reopening a chat, or coming back to one after the phone slept, no longer downloads the whole conversation again when nothing in it changed: Tailscode 1.55 asks whether it moved, and the bridge answers in a single line instead of resending it.

## 1.10.1 — 2026-09-23

- A chat is dated by the last thing said in it: it no longer moves up the list half an hour after it went quiet, and a restart no longer moves every chat it had open to the top.

## 1.10.0 — 2026-09-23

- Updates are followed step by step — download, build, waiting for idle, restart — and every update reports how it ended and which version it landed on.
- The app shows what is new in an update, read from this changelog.
- Live Activities stay on the Lock Screen after a turn finishes, showing how it ended, until you open the chat.

## 1.9.2 — 2026-09-23

- A chat that used agents stops showing as live once its last agent reports back.
- Nested agents are answered where they report, and a background agent whose CLI is gone is shown as gone.

## 1.9.1 — 2026-09-17

- Stopping background work asks Claude Code to stop it, so agents, workflows and shells all end the same way.

## 1.9.0 — 2026-09-16

- A background shell that is stuck is ended and reported, and background work says how long it has been running.
- Background work can be stopped from the app.

## 1.8.3 — 2026-09-16

- A /compact lands once instead of twice, and a compacted chat goes idle when the compaction ends.

## 1.8.2 — 2026-09-16

- A turn that goes silent, or a background shell that disappears, now ends on its own instead of staying live until a restart.

## 1.8.1 — 2026-09-11

- A finished answer is no longer published twice at the end of a turn.

## 1.8.0 — 2026-09-06

- Work Claude Code keeps running between turns is reported, so a chat waiting on a long command shows as working rather than finished.
