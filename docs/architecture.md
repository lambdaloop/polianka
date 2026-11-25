# Polianka on Elixir: how it works now (as of 74f56a2, 2026-11-23)

This describes the running system. It supersedes the build-time spec
(`jcode/dev/sessions/polianka-arch-review/polianka-elixir-spec.md`) wherever the two differ.
Deviations from that spec are listed in §10.

## 1. Shape

One BEAM node (`polianka@127.0.0.1`) runs as the systemd user unit `polianka-elixir`, with roles `core,edge`.

- **Core** owns the event store, projections, topics, the hub web UI (port 8442, tailnet https via tailscale serve) and the core tool handler.
- **Edge** owns everything that touches the machine: the jcode daemons, sandboxes, worktrees, build slots, actions, watches, jobs and the broker.

Core and edge talk over the edge link: a websocket at `/ws/edge` carrying JSON frames with seqs, acks and N-1 protocol support. On one machine the link is a loopback, and a second machine would run an edge-only node. There is no distributed Erlang. The dist ports are loopback-only and denied to sandboxes.

jcode daemons are detached (`setsid`, `KillMode=process`). They outlive node restarts and hot loads, and Session.Server reattaches to them by run dir and saved jcode session id. Each daemon also moves into its own cgroup leaf beside the node's unit (`user@<uid>.service/polianka-jcode/jcode-<hash>`) before exec, so a unit stop or restart never walks the daemons, sandboxes and kernels; a daemon launched before this change stays in the node's cgroup until it is relaunched, and a refused move falls back to the old placement with a line in the daemon log. Daemons already running before the change are moved by `Polianka.Jcode.CgroupMove` (`move/1`, one run dir at a time, rescanning up to 5 rounds). It records each planned pid and its start time in `<run>/cgroup-move.json` before the first write, and `rollback/2` puts live pids back to their old cgroup from that file.

## 2. Supervision tree

```
Polianka.Supervisor (rest_for_one 3/60)
├ Registry Polianka.Registry
├ Task.Supervisor Polianka.Tasks        bounded side work (async_nolink + timeout)
├ Polianka.Roles (one_for_one 5/60)
│ ├ Core.Supervisor (one_for_one 5/60)
│ │ ├ EventStore            core.db single writer, lease, group commit, segments, backups
│ │ ├ EventStore.BlobMirror blobs → backup fs every 10 min
│ │ ├ EventStore.Watch      5 s probe; /health "wedged"
│ │ ├ Core.Bus (rest_for_one 10/60): PubSub, ToolHandler, ExportView, Rollback, Search, Capture
│ │ ├ EdgeLink.Core         single writer for edge events/commands, dedupe by (edge, seq)
│ │ ├ Topics DynSup → Topic.Server per topic (projection, commands, ext /ws/ext conn or native routing)
│ │ ├ Topic.Warmer          starts topic servers at boot (progress in /health)
│ │ └ PoliankaWeb.Supervisor → Endpoint (LiveView, /ws/ext, /ws/edge, /api, /blob)
│ └ Edge.Supervisor (one_for_one 5/60)
│   ├ Egress.Supervisor     per-session CONNECT proxies (network-off sessions)
│   ├ Edge.Runtime          sessions registry, roots, per-topic hosts, adopt, respec, sweeps
│   ├ EdgeLink.Client       outbox in edge.db, runs core commands in a worker
│   ├ Worktrees, BuildSlots spare worktree pools, warm build dirs + sccache
│   ├ Broker                one-shot approved runs outside the sandbox
│   └ Sessions DynSup → Session.Supervisor → Session.Server (gen_statem) + Jcode.Conn
├ Telemetry, SlowLog, Health.Alive
└ PoliankaWeb.Presence
```

Per topic, Edge.Runtime starts:

- **Root.Server**: the manager's wake queue, obligations, sweep (stuck proposals and Start cards), audit card, recovery briefing and prompt refresh.
- **Hosts**: a per-topic supervisor holding Actions.Server (`.pi/hub.json` actions), the Watches hub (v3 watches, guards, wakes) and a JobsFeed per session (swarm and background jobs → `subagents` rows).

Restart budgets keep crashes local: a session parks as `errored` after repeated crashes, and only the node restart (systemd) escalates further.

## 3. Data (§6)

- **Location:** `/nvme1/karashchukl/polianka-data` (local disk) holds `core.db` (events and entities: transcripts, hub commands, checkpoints), `blobs/` (content-addressed), `edge.db`, `search.db`, `web/sidebar.etf`, the cookie and the secret. Backups, per-minute segments and the blob mirror go to the NFS backup dir (`POLIANKA_BACKUP_DIR`).
- **SQLite settings:** `locking_mode=EXCLUSIVE` + WAL + `synchronous=FULL`, one process per db. Reads go through a read pool or the writer, with deadlines; an expired request is dropped and a long read is interrupted.
- **Do not touch:** never open the live `core.db` from outside.
- **Events:**
  - Versioned, with an upcaster chain (`Protocol.Upcast`). Payload schemas come from `priv/protocol/schemas` (`mix polianka.gen`).
  - Projections are pure reducers ported from the Python hub (`Polianka.Projection`).
  - Topic.Server folds its topic's events and checkpoints. Other writers' appends are announced on `store:events`, and followers catch up from the store after any gap.
- **Rollback:**
  - `Polianka.Rollback` keeps a hub.db-compatible event copy.
  - `scripts/rollback_to_ts.py` and `bin/cutover --back` rebuild a TS hub.db from it.

## 4. Sessions and jcode (§5)

- **Daemon:**
  - `Jcode.Daemon` launches `jcode api-bridge` inside the sandbox, with a private `JCODE_HOME` per session and `JCODE_STATE_DIR` set, `JCODE_EXTERNAL_SERVER` for TUIs, and inherited `JCODE_*`, `POLIANKA_*` and `RELEASE_*` variables unset.
  - It only relaunches a daemon that is down, kills ghost listeners on its socket, and compares sandbox specs without version-specific paths.
  - Before reaping a daemon that had children, it writes a relaunch note.
- **Session.Server** (gen_statem: connecting / idle / working / waiting_ask / errored) speaks the harness JSONL protocol.
- **Tools:** configure_tools sets an owner token (60 s grace keeps gates alive across a reconnect), custom Polianka tools are answered in tasks within 100 s, and follow-ups queue while busy.
- **Delivery:** steers are injected with soft_interrupt, and `send_now` injects queued messages.
- **Recovery:** after a relaunch it reads a bounded tail via peek_session. A binary swap happens only when the session is quiet and the daemon has no children.
- **Hub events:** session output becomes durable link events (user, text_done, tool_done, turn summary) and then hub events (`turn.ended`, `turn.error`, cost, transcript entries) via `EdgeLink.Native`.
- **Hosting:**
  - Adopted topics: the manager keeps its TS root home and jcode session.
  - Native topics: workers get their own home `<mgr home>/sessions/polianka/<sid>/jcode/home` and their own daemon.
  - pi: only pi → jcode resume (`Pi.Switch`, `Pi.Sync.import_pi_delta`); pi children become paused jcode children.

## 5. Tools

- **Definitions:** `lib/polianka/tools/defs.json` (roles manager, thread, builder, operator, studio).
- **Edge-side tools** run in `Polianka.Tools`: hub_worktree/hub_git (`Tools.Worktree`, GitLock), hub_spec/hub_fix/hub_studio (`Tools.Files`), hub_watch, hub_action and hub_run_approved.
- **Core-side tools** are serialized by `Core.ToolHandler` with an idempotency key per call: hub_post, hub_result, hub_ask, hub_spawn (Start cards via SpawnPlan/Starts), hub_send, contact_parent, hub_access_request, hub_session, hub_delegate, hub_list, hub_propose_roots and the ledger tools.
- **Human gates:** hub_session complete and hub_delegate require that Lili's latest message asked for it (`last_human`, noted before the send).

## 6. Access (docs/approvals.md)

There is no guard. Enforcement is in the kernel:

- **Sandbox per session:** bwrap with Landlock via `priv/bin/polianka-exec`.
- **Writable:** granted paths, the session's private `/tmp`, its own `dev/sessions/<name>` dirs, worktree dirs and build caches.
- **Masked or read-only:** hub secrets, credential dirs, the live data dir, systemd units and dist ports.
- **Network:** a network-off session gets the egress proxy with allowlisted model, registry and GitHub hosts.

Approvals:

- Sessions launch with their topic's full bounds (project roots, topic folder, granted data dirs), so nothing inside the bounds is requested and nothing restarts (docs/access.md).
- Grants never expire: every card's default is "allow for this topic", and one Access panel in topic settings lists and revokes roots, grants and the delegation.
- `hub_access` shows the enforced record; `hub_access_request` judges against it (covered / granted / card / use this route).
- Only irreversible actions (push or publish, upload, data delete, deploys) and needs outside the bounds reach Lili; cluster jobs are an allowlisted broker route.
- A grant outside the bounds relaunches the sandbox at the session's next tool call, and the session gets a notice.

## 7. Web (§10)

- **LiveView pages:** home/sidebar (cached, persisted across restarts), session page (streams, composer with optimistic echo and pending resend, inline cards, Decisions chip, jobs sheet, model picker, tool-card popups), report, results, ledger, watches, inbox, settings, search, admin and more.
- **Read/write layers:** reads go through `PoliankaWeb.Read` (caches, stale-not-empty on timeouts), writes through `PoliankaWeb.Actions`. Notices are classified by `Polianka.Notice`, and only proven-human rows render as Lili's bubbles.
- **Read-only access:** `hub_view_cookie` gives sessions a read-only view.

## 8. Hosts and topics

- **TS-hosted topic** (TS root over `/ws/ext`) → `Polianka.Adopt.to_elixir(folder, slug)` between turns:
  1. Waits for idle.
  2. The root steps aside (USR2) or stops.
  3. The manager and its children are adopted.
  4. A native topic.hello is published.

  Rollback is `Adopt.to_ts`. All topics except universal-rodent are adopted.
- **New topics:** `polianka topic open` and `bin/pjcode` (jcode `/topic` uses it) create native topics or attach to Elixir-hosted ones, with a picker when no slug is given.
- **Root.Server** wakes the manager: reports, done, failed turns (with an auto-resume hold), action outcomes, watch wakes and manager lines, coalesced over 60 s.

## 9. Operating

- **Build and load:** the hub action `hot-reload-polianka-elixir` builds a release into `/nvme1/karashchukl/polianka-build/elixir/releases`, boot-checks it and hot-loads pure modules.
- **When it restarts:** on supervisor, config, deps or `@vsn` changes. `restart.sh` rolls back to the previous release if the new one is unhealthy.
- **Hot-load rule:** long-lived state holds only MFAs, never closures (`docs/hot-load-audit.md`).
- **Health:** `/health` reports store, backups, warming and the downtime banner.
- **Logs:** `journalctl --user -u polianka-elixir`, plus the slow log at `<data>/slow.log`.
- **Tests:** fast and full commands, tags and the stress recipe are in `docs/testing.md`. `MIX_ENV=test mix test` strips inherited `POLIANKA_*` variables and refuses non-tmp data dirs. e2e tests run in `e2e/run_isolated.sh` (own pid namespace). bwrap and node tests skip when those tools are missing.
- **Lanes:** `scripts/lane.sh new|done <name>` creates and removes worktrees under `var/wt/`.

## 10. Deviations from the build spec

- The guard was replaced by the kernel sandbox (no guard golden tests or replay).
- pi support was removed apart from resume. Phase P was skipped.
- The hub is one node with the edge on a loopback link (a second-machine edge is supported but not deployed).
- Data lives on local disk, with backups on NFS.
- Watch v2 was reverted and v3 is live. The R15 compaction nudge was dropped: jcode manages its own context.
- 17 never-emitted event types were dropped, and 5 rare failure types kept (§4.2 said 22).
