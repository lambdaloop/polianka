# Polianka Elixir rewrite: final session report (polianka-elixir)

**Takeaway:** the hub, hosts and sessions now run on Elixir from `projects/pi/polianka-elixir` (about 830 commits, HEAD 59e18dc). The live hub serves on 8442, and every topic except universal-rodent is Elixir-hosted. jcode sessions run in a kernel sandbox, the guard system is gone, and pi is supported only as pi → jcode resume. The TS code is still in the repo as the rollback.

- Session: 2026-11-21 19:00Z → 2026-11-23 20:30Z.
- Build spec: `dev/sessions/polianka-arch-review/polianka-elixir-spec.md`. Plan: `dev/specs/polianka-elixir-rewrite-build-plan.md`.
- How it works now: `docs/architecture.md`.

## 1. What was built, by stage

| Stage | Result | Evidence |
|---|---|---|
| 0 TS stopgaps (polianka ca5321c) | no dirty scan for finished sessions; one host restart per deploy; background tasks count as busy; dev/ commit off the quit path | ext tests; deployed 11-21 19:25 |
| 1 Spike §12 steps 1-6 | all pass (6a needed jcode §5.3.1): guard p99 0.08 ms with another session suspended 60 s; turn survives a node kill -9; hot load without reconnect; two clients; 200 ms RTT + 30 s partition with an exact transcript | `polianka-elixir/docs/spike-results.md`, r_01M7ZVDJ6NM8R8069C54TRBS19 |
| Lane J (jcode 899b74eb8a) | SDK owner token + 60 s grace, pending gate re-sent on reattach, hello `continue_on_disconnect` | 3 Rust tests, deployed |
| 0 Skeleton | §3.2 supervision tree, codegen from the schemas with upcasters (10,438 payloads round-trip), release, systemd unit | `test/codegen_roundtrip_test.exs` |
| 1 Store + projections | SQLite event store (EXCLUSIVE + WAL + FULL, lease, group commit, segments, verified backups); importer (119,570 events, 24,504 blobs); Python reducers ported, 36 tables equal to the rebuilt hub.db | `test/import_parity_test.exs` |
| 2 Edge / sessions | gen_statem Session.Server, Jcode.Conn/Daemon (detached, reattach), edge link (N-1, outbox, lazy blobs), spare worktree pool (p50 931 ms), build slots + sccache, core tool handler | e2e deploy_mid_turn, spawn_latency, one_topic |
| 3 LiveView hub | all pages, controls, cards, report page, FTS5 search, export view, rollback stream | parity shots in `dev/sessions/polianka-elixir/shots/` |
| 4 Telemetry + pi | LiveDashboard, slow log. The pi adapter was built, then removed at Lili's request (55b8881); pi → jcode resume kept | — |
| Cutover | `bin/cutover` (dry run / `--live` / `--back`); Elixir on 8442 since 11-22 02:50Z; data on `/nvme1/karashchukl/polianka-data` (`scripts/data-move.sh`) | — |
| Hosts on Elixir | Adopt (TS → Elixir per topic between turns, rollback `Adopt.to_ts`), Root.Server, actions runner, watches v3, jobs, broker, prompts | rehearsals 10/10 and 12/12: r_01M8212NR5B3ANPVBACBMFGEVQ, r_01M82T8ZG4FBXSCQ522VCT9VQM |
| Sandbox instead of guard (Lili, 11-22 05:37) | Landlock (`native/polianka_exec`) + bwrap + egress proxy + broker for one-shot irreversible runs; private /tmp per session; project roots auto-approve; grants apply at the next tool call | `docs/approvals.md`, `docs/landlock.md` |
| Parity | `docs/parity-checklist.md` (262 rows): all done or dropped with a reason (§4.2, guard, pi, R15 compaction nudge, fork) | parity-recheck 240/248 @6e4aeab; later lanes closed the 8 partials |
| TS-free | prompts and schemas vendored in priv/, defs.json is the source of truth, `bin/pjcode` launcher + picker (jcode `/topic` prefers pjcode, jcode d1a60f4d3e) | `docs/ts_free.md` |

Other jcode changes:
- JCODE_STATE_DIR (657d20bdc).
- Idle headless workers restored after a restart (5f33f9b99c).

TS fixes along the way:
- b52033d: swarm restore.
- 9fcfda1: jobs view.
- 22471aa, 479d28a, a8d50d8: the TUI attaches to Elixir and steps aside for a switch.
- 81627eb: JCODE_EXTERNAL_SERVER.

## 2. Main bugs found and fixed (root causes)

- **No output, no tools (25adcfc, 9ea45fb):** Elixir-hosted sessions had no Polianka tools, and their output wasn't stored.
- **Hot-load breakage:** closures kept in long-lived state broke after two hot loads (edge command handler, Root.Server callbacks, broker). They are now MFAs. The rule is in `docs/hot-load-audit.md`.
- **Hijacked session (2a28c62):** the state file was per home, so a worker attached to the manager's jcode session.
- **Model switch failed (d6c3fea):** the sandbox masked `~/.jcode`, which broke the auth symlink, so there was no Claude login.
- **Access grants never applied (8db60ad, cb2daae, 2d1ccb9):** the card record wasn't forwarded, spawn dropped "access", and SDK callbacks counted as tools in flight.
- **"Turn failed" with no message (756d6d9, f0e15c1, a0e5741, 742d431):** caused by compaction errors, a history frame over 16 MB, and late tool results.
- **Messages vanishing on the page (1fbb919):** an autolink swallowed `**`, LiveView dropped the unclosed `<strong>`, and every later entry went with it.
- **TUI attached to a ghost server after a binary swap (e4a87cc + jcode fef832e6b):** ghost listeners are now killed, and TUIs get JCODE_EXTERNAL_SERVER.
- **Sandbox relaunched on every release (2203bc7):** the versioned release cookie was in the mask list. A binary swap now also waits while the daemon has children, and the session is told when a relaunch kills its kernels.
- **Carried-over watches dropped at boot (74f56a2):** the topic rows read timed out. Checked live: motobs 3/3 checking, tracktail 1, universal-insect 2.
- **Core wedge at boot:** reads now have deadlines, a watchdog reports "wedged" in /health, the topic list is cached, and an index covers the topic-update lookup.

## 3. Open items

- **universal-rodent is still on TS.** Two switches rolled back because its daemon had a live child (a long job). Retry when it's idle, or force it (Lili's call).
- **The TS code isn't deleted.** It stays the rollback (`bin/cutover --back`, `scripts/rollback_to_ts.py`) until Lili says to delete it. Still TS-tied: rollback_to_ts, parity_shots, some fixture generators, and the adopt/one_topic e2e tests.
- **New topics** started from the TS launcher still begin on TS and hand off (polianka f5b4fe0). `pjcode` / `polianka topic open` start native.
- **Gaps:**
  - Browser → session send ack p95 is 100.4 ms (target 100 ms; optimistic echo p95 17.8 ms).
  - Child prompts aren't refreshed on mode or task-card edits.
  - The soft-interrupt path drops the system reminder.
  - Only manager messages clear obligation waits.
  - hub_unwatch by name fails silently on the edge write path.
  - No live test of a mid-turn grant relaunch through nested bwrap.
- **Tests:**
  - Full suite at 32b0588: 1482 passed, 0 warnings.
  - Load-dependent flakes remain: restart_hold B63/B68, session_live second `:done`. Each passes alone.
  - bwrap/landlock tests skip inside a session sandbox; run them outside, e.g. via an ops session.
- **Cleanup:**
  - Stale branches lane-guard* and wip-lanes can be deleted.
  - Leftover `var/wt/*` worktrees: remove with `scripts/lane.sh done <name>`.
  - Stray worktrees under `pi/dev/worktrees` (db-concurrency-fixes is merged).
  - jcode `.pi/` is untracked runtime state, uncommitted on purpose.
- **Background tasks lost:** "full suite on main" and "merge watchmig and test" were cut by the last sandbox relaunch. watchmig was already merged (3e50a88), and the suite was green before that.

## 4. How to operate

- **Deploy:** hub action `hot-reload-polianka-elixir`. It builds, hot-loads pure modules, and restarts on supervisor, config, deps or `@vsn` changes. `restart-polianka-elixir` only restarts the current release.
- **Health:** `/health` shows store, backups and warming. Logs: `journalctl --user -u polianka-elixir`.
- **Rollback:** one topic: `Polianka.Adopt.to_ts(folder, slug)`. The whole hub: `bin/cutover --back --live`.
- **Live core.db:** never open it from outside; it is EXCLUSIVE-locked.
