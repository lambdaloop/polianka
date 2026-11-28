---
title: Polianka Elixir rewrite build plan
diff_budget: {lines: 35000, files: 400}
commit_policy: current_branch
---
# Polianka Elixir rewrite build plan

> History (2026-11-21): the original rewrite plan. The system as built is in `docs/architecture.md`.


**Takeaway:** TS stopgaps first (half a day), then a 1-2 day spike that stops for Lili, then phases 0-4 in a new repo `polianka-elixir/` running beside the live system on its own URL, data copy and jcode sockets; cutover is one switch with TS as the rollback, only after Lili approves.

Source of truth: `dev/sessions/polianka-arch-review/polianka-elixir-spec.md` (19:07Z). Section numbers below are the spec's. Copy of this plan: `polianka-elixir/docs/plan.md`.

## A. Side-by-side setup (replaces the spec's in-place strangler, §11)

| Item | Live TS (untouched) | Elixir (verification) |
|---|---|---|
| Code | `pi/polianka/` | `pi/polianka-elixir/` (own `git init`, commits there) |
| Web URL | `:8442` / `:8443` usercontent | `:8452` (Phoenix, password auth); until phase 3 a second Python hub on `:8462` fed by the Elixir core |
| Data | `~/.polianka`, `hub.db`, `jcode/dev/` | `polianka-elixir/var/{data,edge,worktrees,cache,export}` (gitignored, on NFS per §6.1.8); `core.db` built by the importer from a **copy** of hub.db + dev/ (`var/import/`), never the live files |
| jcode | shared daemon, `~/.jcode` | private daemons per session, `JCODE_HOME=var/edge/sessions/<id>/jcode-home`, private sockets; tests also set `JCODE_TEST_SESSION=1` |
| Repo worktrees | `jcode/dev/worktrees` | `var/worktrees` (own spares; same git object store via `git worktree`, separate branch prefix `pe/`) |
| Toolchain | Node, pixi | `pixi.toml` in polianka-elixir with conda-forge `erlang` + `elixir` (user-level, no system install); mise as fallback |
| Launcher | `polianka-jcode` | `polianka` CLI (from `polianka-elixir/bin`, not on PATH until cutover) |

Lili tests on `:8452` with new topics started there and with imported copies of existing topics (re-import refreshes the copy). Nothing on the Elixir side writes to `pi/polianka`, the live hub.db, `~/.jcode` or the shared daemon.

## B. Stages, in order

### Stage 0: TS stopgaps in `polianka/` (half a day, §11 last paragraph, §2)
Rebased on guard-loosen (`polianka` 1256f0d or later; coordinate via hub_send before touching ext/).
1. Dirty scan: skip finished sessions in `restartPlan()` and run the rest off the main loop (async `git`), `ext/src/runtime/root.ts` L4035-4043, `ext/src/build/worktree.ts` L529-542.
2. One host restart per ext deploy: `ext/src/actions/actionsrt.ts` L496-505 (no idle-host restart when the root relaunch follows).
3. Background tasks count as busy: `ext/src/runtime/stale.ts` L70-82, `children.ts` L2773 (jcode `background_tasks` / jobs from host state).
4. Shutdown dev/ commit off the quit path: `root.ts` L1014-1020 (detached background commit, or next start).
5. sccache: prebuilt binary in `~/.local/bin` (user-level), `RUSTC_WRAPPER` for sessions via `scripts/dev_cargo.sh maybe_enable_sccache`, cache dir with 30 GB cap.
Tests: ext unit tests for 1-4 (fail before, pass after), `npm test` in ext, e2e subset (children, actions, deploy). Measure deploy restart time before/after (same method as `restart-speed.md`). Report `ready to deploy: <sha>` to the manager.

Spec revision 19:23Z (arch-review) folded in: §3.2 supervision rules, §5.1 daemon identity/reattach, §6.3 store timeouts, backups and disk checks, §9 leases/dedupe, §13a rules are acceptance criteria of the phases that own those modules (phase 1 store/backups/blobs, phase 2 reaping and N-1 versions).

### Stage 1: Spike (§12 steps 1-6) in `polianka-elixir/`
Minimal Elixir app: one `Topic.Supervisor`, two `Session.Server`s (gen_statem) with `Jcode.Conn` to two detached private jcode daemons, a `Guards` decision on every tool call, `EventStore` on NFS (§6.3 pragmas).
| Step | Test (script under `spike/`, log + table in `docs/spike-results.md`) | Pass |
|---|---|---|
| 1 Isolation | A blocks 60 s in a custom tool; 1000 guard decisions in B | p99 < 50 ms non-git, < 150 ms edits with tracked check |
| 2 Survival | 3 min background task in A, `kill -9` the node mid-turn, restart | turn completes, task result arrives, 0 aborts |
| 3 Hot load | recompile + `:code.load` a changed guard module during turns | no reconnect, new rule on next call |
| 4 Two clients | `jcode --socket` TUI client on B's daemon + node; hub message mid-turn | queued as follow-up; both see the stream |
| 5 Two machines | B's edge as a second node over wss under `tc netem` 200 ms RTT, 2% loss, 30 s partition (netns, user-level if possible, else ask manager) | guard p99 unchanged; turn finishes in partition; transcript exact (20-stream stress) |
| 6 Fault matrix | node and daemon `kill -9`, a crash-looping session, a hung store, disk full, hung git, a partition (§12 step 6, §13a rules) | each fault stays contained: no other session affected, errored (not escalated) where the spec says, no lost transcript |
Required in parallel (lane J, §5.3.1): an owner token in configure plus a 60 s grace keeping the overlay, pending and new calls, re-sent on reconnect with the same token, fail closed after; 3 Rust tests. Step 2 runs with and without it to show the gap. **Stop and report the table to Lili.**

### Stage 2: Phase P (optional, ask Lili)
TS stays as rollback, so pruning TS (§4.2) only helps the codegen input. Default if she says no: don't prune TS; the Elixir codegen simply skips §4.2 types (an explicit drop list in `codegen/drop.exs`), and the hub request log is added in Elixir only.

### Stage 3: Phases 0-4 in `polianka-elixir/`
| Phase | Lanes (each owns its files) | Done when (§11) + tests |
|---|---|---|
| 0 Skeleton + codegen | 1 lane: `mix new` umbrella-less app `polianka`, `codegen/` from `polianka/protocol/schemas` (read-only) minus §4.2, `mix release`, systemd **user** unit `polianka-elixir.service` on :8452 | codecs round-trip all TS fixtures (`test/codegen_roundtrip_test.exs`) |
| 1 Store, importer, Topic.Server | L1a `lib/polianka/event_store/**`, `lib/polianka/import/**`, backups; L1b `lib/polianka/topic/**`, `lib/polianka/export_view/**` | one topic runs on Elixir (via the Node hosts of a **copied** TS stack pointed at :8452, own `PI_HUB_URL`); imported projections equal the hub's read tables (`test/import_parity_test.exs` on the hub.db copy); snapshot+replay restore test (§6.3) ; lease refuses a second core; group commit bench |
| 2 Sessions, EdgeLink, dev workflow | L2a `lib/polianka/session/**`, `jcode/**`, `sandbox/**`; L2b `lib/polianka/edge_link/**`, `outbox`, `bin/polianka` attach; L2c `lib/polianka/worktrees/**`, `build_slots/**`; lane J (jcode worktree) §5.3 | deploy mid-turn: 0 aborted turns, a background task survives (`e2e/deploy_mid_turn`); spawn to first turn < 1 s with a spare (`e2e/spawn_latency`); worktree from spare < 2 s on NFS; ported guard golden tests from `ext/test` pass |
| 3 LiveView hub | L3a ranks 1-2 (session page, composer, ask cards); L3b ranks 3-6 (model picker, complete, adopt, resume/kill/reopen); L3c ranks 7-8 + studio, media, reports, overview | ranks 1-4 at parity: playwright screenshots side by side (:8442 vs :8452) reviewed by Lili, then the rest; drafts survive model switch; stream exact after link drop |
| 4 pi client, observability | 1 lane: `polianka/ext`-derived thin pi adapter copied into `polianka-elixir/pi-adapter/` (`local.json` to edge), telemetry + LiveDashboard + slow-call log | pi topics start and resume on Elixir; telemetry visible in the dashboard |
Each phase: full ExUnit suite + ported e2e (`polianka-elixir/e2e/`, black-box wire protocol, playwright from phase 3) green; a second-session review (swarm worker, different vendor when available) of that phase's supervision tree and hot-upgrade path, findings fixed before the phase closes. Max 2 concurrent cargo builds.
No session limits (Lili, 22:38Z): the Elixir build has no `max_live_sessions` cap and no `too_many_live` refusal. Live sessions are unlimited by default and limited only when a topic explicitly sets a number. Test: `test/core/tool_handler/tool_handler_test.exs` starts 25 sessions in one topic with no setting and none are refused, and one refusal is recorded when a topic sets `max_live_sessions: 2`.
e2e runs that start copied TS roots or jcode daemons go through `e2e/run_isolated.sh` (own pid namespace via `bwrap --unshare-pid`), and only at phase gates.

### Stage 4: Soak and cutover (only after Lili approves parity)
- Soak: Lili uses :8452 for real topics; core also writes the export view and a hub.db-compatible event stream into `var/rollback/hub.db` (§11 Rollback).
- Cutover (one step, scripted `bin/cutover`, dry-run first): stop TS root/hub, final delta import, Elixir takes :8442 (or tailscale serve target switch), `polianka` replaces `polianka-jcode` on PATH. Rollback = `bin/cutover --back` (TS hub on the rollback hub.db, old launcher). 3 days with no rollback, then (with Lili's approval) delete TS root + Python hub and archive dev/ as a git bundle.

## C. Every spec section → where it lands
| § | Covered in |
|---|---|
| 0 Decisions | all stages; no passkeys, password auth (phase 1/3); §4.2 not ported |
| 1 Targets | measured in spike (isolation, survival), phase 1 (commit 2.1 ms / batched), phase 2 (0 aborts, deploy ≤ 2/5 s, spawn < 1 s, finished-work space), phase 3 (exact transcript) |
| 2 Causes | stage 0 stopgaps; removed structurally in phase 2 |
| 3.1-3.3 Nodes, tree, replacements | phase 0 tree skeleton, 1 core, 2 edge; one release two roles (`POLIANKA_ROLE=core,edge`) |
| 4.1 Ported surfaces + agent tools | phase 1 (tools on Topic.Server), 2 (tools on Session.Server), 3 (UI ranks) |
| 4.2 Not ported | drop list in codegen; Phase P only if Lili wants |
| 5.1 jcode | phase 2 L2a; schema-parity test ported to `test/harness_parity_test.exs` reading `crates/jcode-harness-api/src`; Node sidecar fallback only if Conn fails |
| 5.2 pi | phase 4 |
| 5.3 jcode changes | lane J in `jcode/dev/worktrees/polianka-elixir`: (1) §5.3.1 owner token + 60 s disconnect grace (`crates/jcode-app-core/src/tool/sdk.rs` L26-57, L319-347), 3 Rust tests; (2) multi-client test; (3) schemars export (nice to have). Back-compatible; TS SDK `schema-parity.test.ts` and Desktop wire unchanged; landed + deployed via manager, batched |
| 6.1-6.5 Data | phase 1 (store, NFS rules, lease, group commit, backups, FTS, blobs, export view), phase 2 (edge.db, session dirs, finished-work lifecycle, jcode home archiving), compaction job + test in phase 2 |
| 7.1 Worktrees | phase 2 L2c: spare pool (2/repo), move-based spawn, background other bases, recycling with target/, tracked-only dirty check, background commit/land |
| 7.2 Builds | stage 0 sccache; phase 2 L2c BuildSlots (K=4), shared caches, test-result cache, remote host kept |
| 8 Deploys | spike step 3, phase 2 (detached daemons without `--die-with-parent`, reap + boot sweep, jcode binary swap after turn, wire.json N-1) |
| 9 Across machines | spike step 5, phase 2 L2b (wss link with pairing token, outbox, policy snapshot, idempotent commands, coalesced deltas, partition banner, lazy blobs, `host` on hub_spawn) |
| 10 Clients | phase 3 (web), phase 2 (`polianka` CLI + attach, TUI as client), phase 4 (pi) |
| 11 Phases | stages 2-4 above, adapted to side-by-side |
| 12 Spike | stage 1 |
| 13 Risks | mitigations mapped: golden tests (2), parity test (2), NFS lease (1), reviews (each phase), restore test (1), netem (spike 5) |
| 14 Open questions | multi-client in spike 4; pool/slot sizes tuned from logs in soak |

## Changes
- New repo `polianka-elixir/` (Elixir release, core + edge roles, LiveView hub, importer, pi adapter, e2e).
- `polianka/` TS stopgaps only (stage 0), plus Phase P if Lili wants it.
- jcode §5.3 changes in this worktree, back-compatible.
- `dev/specs/` this plan.

## Files and interfaces
- `/groups/karashchuk/home/karashchukl/projects/pi/polianka-elixir/**`: everything Elixir (`mix.exs`, `pixi.toml`, `lib/`, `test/`, `e2e/`, `codegen/`, `spike/`, `bin/`, `pi-adapter/`, `docs/plan.md`, `rel/`), `var/` gitignored
- `/groups/karashchuk/home/karashchukl/projects/pi/polianka/ext/src/runtime/root.ts`: stopgaps
- `/groups/karashchuk/home/karashchukl/projects/pi/polianka/ext/src/runtime/children.ts`: stopgaps
- `/groups/karashchuk/home/karashchukl/projects/pi/polianka/ext/src/runtime/stale.ts`: stopgaps
- `/groups/karashchuk/home/karashchukl/projects/pi/polianka/ext/src/build/worktree.ts`: stopgaps
- `/groups/karashchuk/home/karashchukl/projects/pi/polianka/ext/src/runtime/actionsrt.ts`: stopgaps
- `/groups/karashchuk/home/karashchukl/projects/pi/polianka/ext/test/**`: stopgap tests
- `/groups/karashchuk/home/karashchukl/projects/pi/polianka/scripts/**`: sccache (jcode `scripts/dev_cargo.sh` read only)
- `crates/jcode-app-core/src/tool/sdk.rs`: §5.3
- `crates/jcode-harness-api/**`: §5.3
- `sdk/typescript/test/**`: §5.3
- Interfaces kept: harness JSONL protocol (additive only), `/ws/ext` frames (Elixir core speaks them to the Python hub until phase 3), `local.json` for pi, `wire.json` v1 for EdgeLink

## Acceptance tests
- Stage 0: `cd polianka/ext && npm test` green, new stopgap tests fail before/pass after; restart time table before/after
- Spike: `polianka-elixir/spike/run_all.sh` prints the step 1-5 table, all pass
- Each phase: `cd polianka-elixir && pixi run mix test` and `pixi run e2e` green plus that phase's Done-when test above; jcode lane: `cargo test -p jcode-app-core tool::sdk` and `sdk/typescript` schema-parity test green
- Cutover: `bin/cutover --dry-run` then live, `bin/cutover --back` tested on a copy

## Out of scope
- §4.2 features; passkeys; distributed Erlang
- Any write to live hub.db, `jcode/dev/` state, `~/.jcode` or the shared daemon before cutover
- Deleting TS code or the Python hub before Lili approves cutover
- System-wide installs (would ask the manager first)
