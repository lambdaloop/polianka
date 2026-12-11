# Architecture

> How the node is built now (main d46d16ed, 2026-11-28): roles, supervision, data, commands and delivery, sessions, tools, access, worktrees, web. Budget: 3500 tokens.

## 1. Shape

One BEAM node (`polianka@127.0.0.1`) runs as the systemd user unit `polianka-elixir` (web on port 8442, tailnet
https via tailscale serve) with two roles, `core` and `edge` (`Polianka.Roles`):

- **core** owns the data: the event store (`core.db`, SQLite WAL), the per-topic projection, the read model
  tables, the web UI, and the agent tool calls.
- **edge** owns the processes on this machine: jcode daemons and their session servers, the sandbox, git
  worktrees, the broker (commands outside the sandbox), the egress proxy.

The two talk through `Polianka.EdgeLink`: an edge uses `EdgeLink.Client` (websocket to `/ws/edge`, durable
outbox in `edge.db`). The in-node link (`EdgeLink.Local`) and the host link (`Polianka.Host`) are gone (B10); the
hub runs `POLIANKA_ROLE=core` only (B9) and each topic runs in its own topic node (`docs/topic-node.md`). Lint (`mix lint.boundary`) stops a core module calling into an edge module; the exceptions are
listed with reasons in `lint/boundary_allow.exs`.

Main rule: **everything of one topic runs in that topic's own processes** (`Topic.Cell` on core,
`TopicEdge` on edge), so a slow or crashed topic never delays another. Shared processes stay off the hot path.

```
Lili's browser ──LiveView──> PoliankaWeb (reads ETS tables, PageCache)
                                  │ commands (answers, sends)
jcode daemon <──socket──> Session.Server ──events──> Topic.Writer ──> EventStore (core.db)
   ^  (one per session)        ^                                       │ fold
   │                           │ command queue                         v
   └── hub_* tool calls ──> Topic.Server (projection, Topic.Tools) ──> Topic.Tables (ETS) ──> pages
```

## 2. Supervision tree (`lib/polianka/application.ex`)

`Polianka.Supervisor` is `rest_for_one` (3 restarts / 60 s), in this order:

| Child | What |
|---|---|
| `Registry` | names of per-topic and per-session processes |
| `Polianka.Aux` | `Persist.Db` children (small SQLite files such as `edge_state.db`), `Persist.Latest.Index`, the `Polianka.Tasks` task supervisor |
| `Commands.QueueSup` | one `Commands.Queue` per topic (dynamic) |
| `Jcode.LaunchGate` | caps concurrent jcode daemon boots (16) |
| `Polianka.Roles` | `Core.Supervisor` (if the node is core) and `Edge.Supervisor` |
| pollers | `Telemetry`, `SlowLog`, `ReadTiming`, `Health.Alive`, `Health.Sampler` |
| presence | `PoliankaWeb.Presence`, `PageCache`, `PageWarmer` |

`Core.Supervisor` (`one_for_one` 5/60): `Config.Loader`, `EventStore` (+ `ReadPool`), `BlobMirror`,
`EventStore.Watch`, flags, `Core.Bus` (`ExportView`, `Search`, `Capture`), `Core.Indexes` (which topic owns a
session, result, ask...), `Topic.Tables.Heir` + `Topic.Tables`, `EdgeLink.Core`,
`Topics` (dynamic supervisor of topic cells), `Topic.Warmer`, `Janitor`, `Drill`, `Growth`, `Compaction`,
`PoliankaWeb.Supervisor` (Endpoint).

`Edge.Supervisor`: `Egress.Supervisor`, `Edge.Runtime` (the name of the `Edge.Node` supervisor),
`EdgeLink.Client`, `Worktrees`, `BuildSlots`, `Broker`, `Sessions` (dynamic supervisor of
`Session.Supervisor`s).

`Edge.Node` (`rest_for_one`): `Node.Env` (`runtime.db`), `SessionTable` (the only writer of session rows,
ETS), `Node.Topics` (one `TopicSup` per topic holding a `TopicEdge`, the topic's `Root.Server` and `Hosts`),
`Node.Tick` (30 s housekeeping), `Node.Boot` (brings topics up after a restart, 4 at a time).

`Topic.Cell` (`rest_for_one`, temporary under `Topics`): `Commands.Queue`, `Topic.Writer`, `Topic.Server`,
`Topic.Cell.Idle`. An idle cell stops or hibernates (`Topic.Idle` counts holders such as open pages).

Every process state is a struct with `@vsn` and `code_change/3`; `mix polianka.state_shapes` fails when a
struct changes without a `@vsn` bump (see `docs/deploy.md`).

## 3. Data

- **Event store** (`lib/polianka/event_store/`): one writer GenServer per database file, `unix-excl` VFS,
  WAL, `synchronous=FULL`; reads go to `ReadPool` (read-only connections) and return raw rows. Blobs are
  content-addressed files, mirrored off-machine by `BlobMirror`. `Backup` writes zstd snapshots kept by age;
  `Compaction` and `Drill` (restore drill) run periodically. Details: `docs/read-pool.md`, `docs/cold-start.md`.
- **Topic server** (`Topic.Server`, single writer of one topic): appends events, folds them into the
  projection (`Polianka.Projection`), and runs agent tool calls for its topic (`Topic.Tools` ->
  `Tools.Hub` / `Tools.Dispatch`). The work lives in `Topic.Restore` (start, checkpoint, fold),
  `Topic.Write`, `Topic.Effects` (broadcasts after a fold), `Topic.CommandLog`, `Topic.NativeAnswer`.
- **Direct event path** (`Topic.Writer`, step 21): session events from the edge are appended by the topic's
  own writer with group commit per topic (commit p50 16 ms -> 2.2 ms). It is ordered before `Topic.Server` in
  the cell, so a server crash does not restart it.
- **Read model** (`Topic.Tables`, step 11): each topic's projection rows are mirrored into per-topic ETS
  `ordered_set` tables at fold time (`Topic.TableSync`), which announces `{:folded, seq, tables, keys}` on
  PubSub `"topic:<tid>"`. Pages read ETS directly instead of calling the topic process. `Topic.Tables.Heir`
  keeps the tables alive across a topic restart. Checkpoints are v2 (`ckpt2:<topic>`).
- **Location**: `/nvme1/karashchukl/polianka-data` (local disk) holds `core.db`, `blobs/`, `edge.db`,
  `search.db`, `web/sidebar.etf`, the cookie and the secret. Backups, segments and the blob mirror go to the
  NFS backup dir (`POLIANKA_BACKUP_DIR`). Never open the live `core.db` from outside: work on a copy.
- **Events** are versioned with an upcaster chain (`Protocol.Upcast`); payload schemas come from
  `priv/protocol/schemas` (`mix polianka.gen`). Projections are pure reducers (`Polianka.Projection`).
- **Boundary structs** (step 04): every stored event and ledger entry is parsed strictly at the boundary.
  `mix replay.check --dir <copy>` parses every stored event of a scrubbed `core.db` copy with today's parsers
  and must report 0 failures.
- **Config** (`Polianka.Config`, step 14): one schema, layered loader, `Config.get/1`. `docs/config.md` is
  generated from the schema (`mix config.docs`); `polianka.lint` refuses direct
  `Application.get_env(:polianka, ...)`.

## 4. Commands and message delivery

Everything the hub asks an edge or a session to do is a **command** in one log (step 06):
`command.created` when accepted, `command.result` when answered, both ordinary events of the topic (for
edge commands, of the hidden topic `"_cmd:<edge>"`, `EdgeLink.CmdLog`). Folding gives the open commands, so
nothing else is stored.

- `Commands.Queue` (one per topic): commands for one node go out one at a time and in order, **steer before
  follow_up**; different nodes run in parallel. `Commands.Dispatch` tries up to 5 times with backoff until the
  deadline; a poison command dies and the next one goes.
- `Commands.Held`: when the target is away (`{:error, :held}`) the command is parked, not retried, and still
  expires by its deadline. `release/2` (the owner resumed) makes it ready; watch wakes that are follow_ups
  are merged into one message (step 09).
- `Commands.Stuck`: a command open more than 5 minutes shows on the Health page.
- Manager messages and watch wakes use the same queue (steps 08, 09).
- `Edge.Delivery` (replaced `Edge.Outbox`): a message for a session is a queued command; `Session.Server`
  deduplicates by hub command id (`seen_cmds`, persisted, so a reconnect or node restart acks a re-hand instead
  of sending it again). On a relaunch the connect task reads the topic's `injected` marks
  (`Session.Server.Connect.delivered_cmds/1`) and drops in-flight inputs the old daemon already took; a failed
  read sends them again (at least once beats losing a message). One delivery writes up to two `input.delivered`
  events (the edge's hand-off mark: `sent`, `queued`, `prompt`, ..., then jcode's `injected`). A message record's
  `model_got` counts `injected` only (`Records.Message.model_count/2`).

**Acks from jcode** (`Harness.Jcode.Acks`, step 19): the command id is jcode's `client_msg_id`.

| jcode frame | command.result |
|---|---|
| `message_accepted{client_msg_id, disposition}` | `accepted` |
| `message_accepted{.., duplicate: true}` | none (idempotent) |
| `message_injected{client_msg_id, turn_id}` | `delivered` |
| `message_discarded{client_msg_id, reason}` | `failed`, retryable only for `session_closed` |

Chat bubbles read the projected `message_status` row (step 07); Resend is offered only for `failed` and
`expired`.

**Restart and replay** (steps 27-35): on reattach, inputs that were accepted but not delivered are settled or
resent by these rules, each added after an incident (see `docs/lessons.md`):

- accepted inputs are settled on resume, not blindly resent (9cfc86b0);
- a steer ack must match the command id, not a client id like `steer-N` (46216ca3: every reattach resent it);
- a resend after `session_closed` uses a fresh wire id `<cmd>~n`, because jcode silently drops a
  `duplicate: true` input (8e5e0ed0); a relaunch renews every id (3157cbe1);
- accepted inputs older than 10 minutes are not resent but show as `expired` with Resend offered, not dropped (697df466, ed46b1a5); long turns are not mistaken for
  lost ones (a9571abf).

## 5. Sessions and jcode

- `Session.Supervisor` (`one_for_all`): `Budget`, then `Jcode.Conn` + `Session.Server`. `Session.Server` is a
  `gen_statem` split by concern under `lib/polianka/session/server/` (turns, frames, sends, delivery, resume,
  connect, gate...).
- `Jcode.Daemon` launches `jcode api-bridge` inside the sandbox with a private `JCODE_HOME` per session and
  inherited `JCODE_*`, `POLIANKA_*`, `RELEASE_*` variables unset. Each daemon moves into its own cgroup leaf
  (`user@<uid>.service/polianka-jcode/jcode-<hash>`), so a unit restart never walks the daemons. That needs
  the BEAM itself under the user manager: `bin/polianka-node start` runs a topic node in a
  `systemd-run --user --scope` when that works (`POLIANKA_NODE_NO_SCOPE=1` turns it off), otherwise the node
  stays in the login session's scope and logs "no user-manager cgroup".
- jcode daemons are detached (setsid, `KillMode=process`), so a node restart keeps turns running; after a
  restart `Node.Boot` starts the topic edges (4 at a time) and `Session.Boot` reattaches sessions (5 per
  100 ms, after an orphan-daemon sweep).
- `Session.Delta` coalesces text deltas (50 ms / 4 KB) on PubSub `"node:<sid>"`; `LiveTool` shows live tool
  rows (`tc:<call_id>`) until the durable row replaces them; `SinkHold` pauses the jcode socket under
  backpressure.
- The harness is behind six behaviours (`Polianka.Harness`, `.Wire`, `.Session`, `.Control`, `.Models`,
  `.Home`), called through `Polianka.Harness.H`; a test installs a fake with `Application.put_env/3`.

## 6. Edge side per topic

`Edge.Router` (stateless) routes each edge message to its topic's `TopicEdge` by the session row, the
command's `"topic"`, or the parent's row. Two topic edges never call each other. `TopicEdge` is the only
writer of its topic's edge state (root and hosts pids, autonomy, settings, relaunch bookkeeping, held inputs,
io jobs); its bodies are in `TopicEdge.Calls/.Casts/.Infos/.Boot`. Commands are handled by families under
`Edge.Commands.*`, side effects go through the `Edge.Effects` port. `Edge.Runtime` (281 lines) is only the
facade other code calls.

## 7. Tools

Agent `hub_*` tool calls run in the caller's topic (`Topic.Tools`, step 05). Reads that can name another
topic go through `Tools.Hub.Lookup` (local row, then `Core.Indexes`); see `docs/tools-proj-reads.md`. The
advertised tool list is pinned by `test/tools/advertised_snapshot_test.exs`. Definitions are in
`lib/polianka/tools/defs.json` (roles manager, thread, builder, operator, studio). Edge-side tools
(`hub_worktree`, `hub_spec`/`hub_fix`, `hub_watch`, `hub_action`, `hub_run_approved`) run in `Polianka.Tools`;
every call has an idempotency key. `hub_session complete` and `hub_delegate` require that Lili's latest
message asked for it (`last_human`).

Per topic, `Root.Server` holds the manager's wake queue, obligations, sweeps and recovery briefing, and
`Hosts` holds `Actions.Server` (`.pi/hub.json` actions), the watches hub and a `JobsFeed` per session.
New topics come from `polianka topic open` / `bin/pjcode` (jcode `/topic`).

**Media limits.** The hub keeps files up to 10 MB (`Tools.Attachments`, `:max_upload_bytes` for the web composer);
a larger file is refused with the size and what to do. A video is shrunk by the sender with one fixed command
(`Tools.Attachments.video_recipe/0`, also in the session prompt `priv/prompts/base.md`): H.264 High, 720p max,
keyframe every 2 s, faststart, 30 fps max, AAC mono 64k (`-an` when silent). About 30 s fits in 10 MB; for a longer
clip lower `-maxrate` and `-crf` or cut it, or send a link.

```
ffmpeg -i in.mp4 -vf "scale=w='if(gt(iw/ih,16/9),min(1280,iw),-2)':h='if(gt(iw/ih,16/9),-2,min(720,ih))',fps=30" -c:v libx264 -profile:v high -pix_fmt yuv420p -crf 28 -preset medium -maxrate 2500k -bufsize 5000k -force_key_frames "expr:gte(t,n_forced*2)" -sc_threshold 0 -movflags +faststart -c:a aac -ac 1 -b:a 64k out.mp4
```

## 8. Access and sandbox

`docs/access.md` (access v2: seven rules, bounds once per topic, one record, grants never expire),
`docs/approvals.md`, `docs/landlock.md` (`polianka-exec`, Landlock rights), `docs/egress.md`. Code:
`lib/polianka/access/` (`Bounds`, `Table`, `Judge`, `Record`, `Apply`, `Policy`, `GitDirs`, `Envelope`),
`Polianka.Sandbox.SelfTest` (launch self-test).

## 9. Worktrees

`lib/polianka/worktrees/` (step 12, git-only layout): trees live in `<repo>/dev/worktrees/<name>` on
`polianka/wt/<topic>/<name>` with an owner line; `list` derives `in_use / landed / stray / old_layout` from git
(`Worktrees.State`). One `Worktrees.Repo` process per repository serializes ref changes (a serial lane);
reads (`Worktrees.Dirty`) never wait on it. A spare pool per repo makes a spawn ~0.3 s on NFS. Every git call
goes through `Worktrees.Git` (MuonTrap, timeouts, per-repo `GitLock`). A land runs `Worktrees.LandCheck`: a
caller's `check`, else git config `polianka.landcheck`, else the tree's `scripts/land_check.sh`.
`mix worktrees.migrate` moves first-layout trees.

Hot-path reads come from `Worktrees.Snapshot` (ETS, `lib/polianka/worktrees/snapshot.ex`): per repo the
`git worktree list` rows, the owner files and the merged polianka/wt branches as `{branch, tip}` pairs. `Trees.snapshot/1`
serves it and rebuilds in the background once it is older than `worktree_snapshot_ms` (20 s); a missing snapshot is read
at once. `hub_worktree` refresh paths rebuild synchronously. `Worktrees.Prune` (`lib/polianka/worktrees/prune.ex`) runs
every `worktree_prune_every_hours` (24 h; first run 10 min after boot). It takes a `polianka/wt/` tree under `dev/worktrees`
only when the tree is clean, its HEAD is the tip merged into main, no process runs in it (`/proc` cwd scan), no git
operation or build seeding is running, and its owner session is complete or idle with its last activity `worktree_prune_idle_days`
(2) days old. A tree with no owner file is judged by its last commit alone; an owner row that cannot be found keeps the tree.
`worktree_prune_apply` is false by default (dry run only). Apply deletes the tree in place: it removes every entry
except `.git`, then the `.git` file, the tree directory and last the admin entry (`.git/worktrees/<name>`). It never runs
`git worktree remove` or `--force`, and it keeps the branch. A tree with an ignored file outside the build cache
(`_build`, `deps`, `node_modules`, `.pixi`, `.elixir_ls`, `cover`, `tmp`) is kept. A partial failure keeps the link, so
the next run retries it. `hub_worktree create` with the same name reattaches the kept branch at its tip. Each run writes
`var/log/worktree-prune/<stamp>.tsv` before its first delete (the manifest: rows say `to remove`), then again with the
outcome. The periodic run looks under the cwd and under every topic's approved project roots; its last summary is shown
as `worktree_prune` in the health report. An `only` option limits a run to named trees (one-tree trial). Manager op:
`hub_worktree prune` (dry run).

## 10. Web

Phoenix LiveView, routes in `lib/polianka_web/router.ex`. Pages read ETS (`Topic.Tables`) and the
`PageCache` (warmed by `PageWarmer`), and subscribe to `"topic:<tid>"` / `"node:<sid>"`. Attention pages
(`lib/polianka_web/attention/`): Sessions, Needs you (`/needs`), Findings (`/findings`), Loose ends (`/loose`),
Activity (`/activity`), one tab row (`Attention.Nav`). Operations: `/health` (JSON), `/status`,
`/dashboard` (LiveDashboard), `/admin`.

## History

Replaced since 2026-11-23: global `Core.ToolHandler` (step 05, 19b0982d), the `Edge.Runtime` GenServer
(step 10, f49772d6), `Edge.Outbox` (step 06, 0a6f24db). Step log with commits: jcode repo,
`dev/sessions/architecture-build/progress.md`. Old plans and audits: `docs/history/`.
