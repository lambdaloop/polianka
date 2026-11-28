# Debugging

> Triage order, logs, rpc, and procedures per symptom (hangs, messages, sessions, pages, flakes). Budget: 2000 tokens.

## 0. Triage in this order (two minutes)

1. **Is the running code the code you think?** Most "the fix did not work" reports were old code:
   a fix on main but not deployed, a process that predates a hot load, a jcode host on an old
   binary. Check the `readlink` of the `current` release (named `<sha>-<time>`, under `var/releases/` or `$PE_RELEASES`), the last `var/hot-reload.log` verdict, and `/health`
   `builds` (jcode build per host). `/health` has no commit sha. A hot load leaves old closures and old process state running until
   the process restarts.
2. **Display or data?** Before touching UI code, look at the store. If the event log or the
   projection holds one row and the page shows two, it is a display bug (bubble matching, stream
   ids, LiveView patch). If the store holds two, it is a delivery bug. Every duplicate-bubble round
   spent its first hour on this question.
3. **Which process owns it?** Each fact has one writer (see architecture: Topic.Server for topic
   state, TopicEdge for edge topic state, SessionTable for session rows, Session.Server for a
   live session). Find the writer, then read its state.
4. **Is something blocked?** A message that hangs, a page that stalls, a call that times out: look
   for a busy process before looking for a logic bug (section 3).

## 1. Logs and where they are

| What | Where |
|---|---|
| Node log | `journalctl --user -u polianka-elixir -S -10min` (Logger, crashes, GenServer timeouts) |
| Slow operations > 1 s | `<data>/slow.log` (`Polianka.SlowLog`, one JSON line per slow call, with the call site) |
| Hot reload / restart verdicts | `var/hot-reload.log` (Decide refusals, Watch verdicts, fallback restarts) |
| Command lifecycle | `command.created` / `command.result` events in the topic's event log (step 06) |
| Duplicate bubbles seen by a browser | `dup_beacon` lines in the node log (`lib/polianka_web/dup_beacon.ex`) |
| jcode daemon of a session | the session's `JCODE_HOME` logs (path on the session's admin row) |
| Page read timings | `Polianka.ReadTiming` (per page, logged when slow) |

`<data>` is the data directory (`/nvme1/karashchukl/polianka-data` on this host, `Config.get` key
`data_dir`). Never open the live `core.db` for writing. For reads, snapshot it first with
`scripts/db-snapshot.sh` and query the copy.

## 2. Look inside the running node

```bash
var/releases/current/bin/polianka rpc 'IO.inspect(Polianka.Health.report(), limit: :infinity)'
var/releases/current/bin/polianka rpc ':sys.get_state(Polianka.Edge.SessionTable) |> IO.inspect()'
var/releases/current/bin/polianka rpc 'Process.whereis(Polianka.EventStore) |> Process.info(:message_queue_len) |> IO.inspect()'
```

- `/health` (JSON) and `/status` (HTML) show queues, stuck commands (`Commands.Stuck`, > 5 min),
  slow-log counts, builds per host and backup state.
- `/dashboard` is Phoenix LiveDashboard: process list sorted by message queue or reductions,
  ETS tables, OS data. Use it to find the busy process.
- `Polianka.Health.Sampler` samples every shared hot-path process and the largest topic cells every
  5 s (Health row `queues`) and warns when a queue stays over 500 for 30 s. That warning names the
  bottleneck.
- `:sys.get_state/1` on a topic: look the pid up in `Polianka.Registry` by `{:topic, tid}`.
  Do not call it in a loop on a busy process: it queues behind the work.

## 3. Hangs, stalls and timeouts

Most stalls in the history were one shared process doing slow IO (git, disk, NFS, file server,
report reads, sandbox spec builds) inside `handle_call`, so every caller waited, or hit the 5 s
`GenServer.call` default and treated "busy" as "gone".

1. Find the process with the long queue (`/dashboard` sorted by message queue, or the Sampler
   warning).
2. `Process.info(pid, :current_stacktrace)` over rpc shows what it is doing right now.
3. `slow.log` shows the call site that took the time.
4. Fix pattern: move the work into `Polianka.Tasks` (Task.Supervisor) or `Slow.run_io`, reply
   from the task, and make a timeout mean "busy" (retry, keep the session) rather than "dead".
5. Add a test with a deliberately slow dependency (see `test/latency`, `test/fault`).

## 4. Messages: lost, late, duplicated, stuck "queued"

Delivery path: page or tool → `Commands.Queue` (per topic) → `Commands.Dispatch` →
`Edge.Delivery` → `Session.Server` → jcode daemon → ack mapped by `Harness.Jcode.Acks` →
`command.result` → projected `message_status` row → bubble.

1. Get the command id (from the `command.created` event for the send, or the bubble's row in the
   projected `message_status` table).
2. Follow it: `command.created` → dispatch attempts → `accepted` / `delivered` / `failed` →
   `command.result`. A command with no result after 5 min shows up in `Commands.Stuck`.
3. If it is held: `Commands.Held` parks commands while the target session is away; release
   happens on reattach. A long-held command usually means the session never came back.
4. Duplicated input in the transcript (the daemon got it twice): check that the resend used a fresh
   wire id (`<cmd>~n`) and that accepted inputs were settled (see the replay rules in
   architecture.md). Duplicated bubble with one transcript row: display, check bubble matching by
   command id.
5. Reproduce reconnects with `scripts/repeat_race.sh` and stream doubling with
   `scripts/dup_stream_check.py`.

## 5. Sessions, daemons and sandbox

- **Session will not start / resume**: the start is async. Look for the `command.result` of the
  launch and the node log line from `Jcode.LaunchGate` or the sandbox spec. A common cause is a
  write grant overlapping a blocklisted path (`var/`), which refuses every start.
- **EROFS / permission denied in a session**: read the effective record (`hub_access` from inside,
  or `Polianka.Access.Record` over rpc). Rules are in `docs/access.md`. Widening a grant needs a
  sandbox relaunch, narrowing does not.
- **Orphan daemons or stray processes**: each session runs in its own cgroup leaf (architecture.md,
  "Sessions and jcode"). `Session.Boot` sweeps orphans before reattach.
- **Stale sessions after a deploy**: `scripts/relaunch-stale.sh` (or the topic admin action) relaunches
  sessions whose host runs an older build.

## 6. Pages and UI

- Reproduce against the live hub read-only: get a cookie with `hub_view_cookie`, then
  `scripts/live_ui_check.sh`, `click_check.sh`, `overlap_check.sh`, `broken_images.sh`,
  `card_buttons_check.sh`, `page_timing.sh`, `latency_check.sh URL NID`.
- Screenshots before/after: `scripts/shots.py before|after|compare`.
- For a repro that writes, run a private copy: snapshot `core.db` into a temp data dir and start a
  release on another port. Never point experiments at the live data dir.
- LiveView patches drop client-only state (open `<details>`, scroll). If a bug only appears after
  an update, test with a patch while the element is open.

## 7. Tests that fail only sometimes

`--repeat-until-failure 50` on the file, or `scripts/repeat_race.sh`. Passes alone, fails in the suite:
shared name, tmp dir or env. Known flakes and rules: `docs/testing.md`.

## 8. When you have a hypothesis

- Write it down as inferred until a log line, a test or a trace shows it. Several incidents posted
  the first hypothesis as a finding and had to retract it.
- Prove the fix with a test that fails before and passes after, then check it live after deploy
  (running release sha, the page). "Ready for hot reload" is not done.
