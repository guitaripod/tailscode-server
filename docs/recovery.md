# Staying up

What the server does so that nobody has to restart it by hand: it keeps itself apart from the
work its agents start, it ends one chat's work when the machine stalls instead of waiting for a
person to end everybody's, it ends itself when it has stopped answering so the service manager
starts it again, and it stops within seconds when asked to. `GET /recovery` shows all of it.

The first two need Linux and systemd; the watchdog and the fast stop work on macOS too.

## Apart from the work

Under systemd every process a turn starts lands in the service's one control group, beside the
server. A memory limit on that group slows the server with the builds it hosts, and a hundred
busy children each get the same share of the processor as the server does, so the one process
that could stop a runaway chat is the one that stops answering.

A service that owns its control group (`Delegate=yes`) divides it when it starts:

```
tailscode-server.service
├── server            the server alone: first at the processor, never swapped out
└── work              where the limits are
    ├── <chat id>     one chat's CLI and everything it started
    ├── <chat id>
    ├── titler, experts, agents
    └── strays        terminals and anything else the server started
```

A chat's CLI is started through the server's own program (`tailscode-server enter-work
<group> <program> …`), which steps into the chat's group and then becomes the CLI, so everything
the CLI starts is born there. It also makes the work the first thing the kernel ends when the
whole machine is out of memory (`oom_score_adj` 600), and gives the CLI back the ordinary
meaning of `SIGTERM`, which a child of the server used to inherit as ignored.

| Variable | Default | Meaning |
|---|---|---|
| `BRIDGE_WORK_MEMORY_HIGH` | 60% of memory | Past this the kernel takes memory back from the work and holds it back. `10G`, `60%`, `max` |
| `BRIDGE_WORK_MEMORY_MAX` | 80% of memory | The work can never pass this: the kernel ends the chat that asks for more, whole |
| `BRIDGE_WORK_SWAP_MAX` | half of the high limit | How much of the work may be written out to swap. Bounded so that work past its limit is held back, which the server can read and act on, instead of trading pages with the swap device for hours |
| `BRIDGE_WORK_CPU` | `100` | The work's share of the processor against the server's 10000: a weight from 1 to 10000, or `idle` |
| `BRIDGE_WORK_GROUPS` | on under a delegated unit | `0` keeps everything in one group, as before 1.53.0 |

Limits on the unit itself (`MemoryHigh=`, `CPUWeight=idle` in a drop-in) still apply to the
whole service, the server included. Put them here instead.

A unit written by an installer before 1.53.0 does not say `Delegate=yes`. The server writes
`tailscode-server.service.d/10-self-recovery.conf` beside it the first time it starts and takes
one more start to be under it, before any chat is read. `BRIDGE_SERVICE_SETTINGS=0` leaves the
unit alone.

## Every core of a Mac

launchd holds a job whose plist names no `ProcessType`, and everything the job starts, to the
scheduling of background work. On an 18-core M5 Pro every build of every agent was packed onto six
cores while the rest stood idle: one test build took 218 seconds that way and 27 with the key.
`nice`, `taskpolicy` and the quality of service a process asks for itself change nothing about it.

The installer writes `ProcessType` `Interactive`. A plist from before 1.86.0 is given that one key,
nothing else in it touched, the first time the server starts: a job of its own
(`com.guitaripod.tailscode-server.settle`) unloads the service and loads it again, before any chat
is read, and puts the plist back if launchd will not take it (`settle.log` in the state folder says
what happened). A plist that names a `ProcessType` already keeps the one it has, and so does a
service under a label of your own. `BRIDGE_SERVICE_SETTINGS=0` leaves the plist alone. The server
still runs its agents at `nice` 10, so what you do on the Mac yourself comes first.

## Work that is over reads as over

A hosted agent (Oh My Pi, opencode) keeps its background jobs in its own process and writes down
when one ends. A job that dies with the agent gets no such line, so the server does not go by the
record alone: a job counts as running only while the process that started it is the one the chat has
now. Such a chat used to look busy for good, and it held back the server's own updates too, which
wait for a quiet machine.

Stop background work ends a hosted agent's jobs by ending its process and everything that process
started, because the agent has no word for ending one job from outside. The next message starts the
agent again on the same conversation, and it is told that the work was stopped. Whatever the chat
was said to carry is gone after the press, also when nothing was running behind it.

## One chat instead of all of them

A machine out of memory does not stop. It moves pages to disk and back, everything slower each
second, until somebody restarts the server and takes every chat down to free what one held.

Every three seconds the server reads how much of the last ten seconds the machine, and its own
work, stood waiting for memory (the kernel's pressure figures). When the machine has stalled 25%
of the time, or the work 40%, for thirty seconds:

1. Processes a chat left running more than ten minutes after its CLI went away are ended.
2. If the stall holds, the chat whose processes hold the most memory is ended, whole and alone.
   The chat says so, with the numbers, and waits under Pending in the apps.
3. It rests 45 seconds and looks again.

A stall on a machine where the server's work holds less than a tenth of the memory is not the
work's doing: nothing is ended, and the log says so once. `BRIDGE_RELIEF=0` turns all of it off.

Work that reaches `BRIDGE_WORK_MEMORY_MAX` is ended by the kernel, the whole chat that asked for
more and nothing else. The chat waits under Pending the same way.

### Going on by itself

A chat ended for memory is not over. Its turn is set aside with what it had done (`pending` on its
row, `cause`, `bytes` and `picksUp` on its interruption), and the server goes on with it once the
machine has stalled less than 5% of the time for `BRIDGE_PICK_UP` seconds (60) and has room for what
the chat held. One goes at a time, the one that has waited longest first, with up to two minutes
before the next. No chat asks for more than half of what the work of all of them may take
(`BRIDGE_WORK_MEMORY_HIGH`, or the machine's memory), and the longer one waits the less it asks for:
half of that after ten minutes, nothing after thirty. So a chat that held more than is ever free does
not wait on an idle machine. Its model is told why
it stopped and to hold less at once: fewer jobs in parallel, one build at a time.

A chat that is ended again each time it goes on is picked up three times in three hours, at once, then
after five minutes and after fifteen. Then it is pinned and left to you, and says so. A message from
you takes a waiting chat back at any time, "Continue now" goes on without waiting, and one you carried
on in a terminal is let go. Waiting chats survive a restart of the server. `BRIDGE_PICK_UP=0` leaves
every one of them to you.

## A server that has stopped answering

A process that is running is not a process that answers. On a thread that takes part in neither,
the server asks itself two things every five seconds: does the listener answer a request, and
have the actors run lately. When the listener has not answered for `BRIDGE_WATCHDOG` seconds
(90; `0` turns it off), or the actors have not run for twice that, it writes what it saw to
`watchdog.log` in its state folder (every thread's name and state, and every thread's stack in
`watchdog-stacks.txt` where the machine has `eu-stack` or `sample`), ends its work, and exits
with status 70. The service manager starts it again, and that start reads every open turn back
from the journal. Those turns are picked up again without being asked, unless the server had
already ended itself in the half hour before: then something a turn does is what wedges it.

Under systemd it also feeds the manager's own watchdog from that thread, armed by the server at
twice the limit rather than by a line in the unit, so a unit never outlives the program that
feeds it. That one catches a process stopped whole.

## Asked to stop

A stop used to wait on every open stream until systemd's patience ran out and it killed the
service with nothing written. Now the moment the signal lands the server writes everything it
knows to disk, ends all the work at once, and exits; ten seconds later it exits regardless.

## Proving it

`scripts/test-recovery.sh` runs each of these on real systemd, with a stand-in for the CLI that
holds memory and burns processor time on request: the groups, the chat list and a search timed
under load in the old arrangement and the new, a chat ended for a stall while another is left
alone, a chat ended by the kernel at the hard limit, a server wedged on purpose and one stopped whole, a restart with a stream open, and a
unit from an earlier installer brought up to date.
