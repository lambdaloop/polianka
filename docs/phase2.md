# Phase 2: native sessions, EdgeLink, dev workflow (lane contract)

Spec: §3.2, §5.1, §5.3, §6.2 (edge.db), §6.5, §7, §8, §9, §10 (CLI), §13a. Plan: docs/plan.md Stage 3 row 2.
Done when (all observed, logs in var/e2e/):
- `e2e/deploy_mid_turn`: node restart (and a `systemctl --user restart`-equivalent kill of the release) during a turn with a gated tool call and a 3 min background task: 0 aborted turns, the gate is re-sent after reattach (jcode §5.3.1 owner token), the background result arrives.
- `e2e/spawn_latency`: hub_spawn to the child's first turn < 1 s with a spare worktree; worktree from spare < 2 s on NFS.
- guard golden tests ported from `polianka/ext/test` pass (`test/guard/golden_test.exs`).
- `test/harness_parity_test.exs`: every request/event variant in `crates/jcode-harness-api/src` (read from the jcode checkout) is known to `Jcode.Conn` or in an explicit ignore list.
- session crash transcript continuity: kill a Session.Server mid-turn, no lost or duplicated events in the store (review B3).
- second-session review of the phase 2 supervision tree and hot-upgrade path, findings fixed.

Toolchain and rules: as docs/phase1.md (own MIX_BUILD_ROOT=_build_<lane>, no deps.get or mix.exs edits: ask the lead, private jcode only: JCODE_HOME under /tmp, JCODE_TEST_SESSION=1, runtime dirs under /tmp/pe-run, fake LLM test/support/fake_llm.py; never the live hub, its db, the shared jcode daemon or polianka/ files). jcode binary: `PE_JCODE_BIN` (default ~/.jcode/builds/versions/3780cbe6c/jcode; lane J's owner token needs a build of jcode main after eac1aaa852 lands, the lead provides the path). Timeouts: gate and git checks < 3 s (jcode auto-backgrounds a tool after 3 s including the gate wait, spike finding 4).

## Lanes (no two own the same file)

### L2a sessions + jcode (`lib/polianka/session/**`, `lib/polianka/jcode/**`, `lib/polianka/sandbox/**`, `lib/polianka/guard.ex`, `lib/polianka/guard/**`, `test/session/**`, `test/jcode/**`, `test/guard/**`, `test/harness_parity_test.exs`, `e2e/deploy_mid_turn/**`)
- `Session.Supervisor` per session (one_for_all: Session.Server + its Conn), restart budget inside it (5 in 60 s → errored, never escalates; classify exits: normal/shutdown not counted, review S4 off-by-one fixed).
- `Session.Server` as `:gen_statem` (`connecting | idle | working | waiting_ask | errored`), struct state with `@vsn` and `code_change/4` (review S3, S5). Connect runs in a Task under Polianka.Tasks with a deadline; `send_message` in errored replies `{:error, :errored}`; `resume` leaves errored.
- `Jcode.Conn` split out of the spike server: framing, request ids, events, custom tools, gate; hello with `continue_on_disconnect: true`; `configure_tools` with `owner_token` (random 32 chars persisted in the session dir) and `owner_grace_ms` 60000; negotiate current + previous harness version; line length cap; send_timeout (S10).
- `Jcode.Daemon`: detached, identity = socket + /proc start time, pid file in the session dir, staggered reattach on boot (≤ 5 per 100 ms), respawn + resume the jcode session from its home, errored after 3 failed starts, reap on complete/kill, boot sweep that never kills a reused pid, the shared daemon or another edge's daemons; binary swap only after the turn with bg tasks drained (§8).
- `Sandbox`: bwrap argv ported from `polianka/ext/src/.../sandbox.ts` without `--die-with-parent` (§5.1).
- Guard: policy struct from the topic's access, path boundary + symlink resolution (review N4), golden tests ported.
- Session state: outbox seq recovered from the store on restart (B3), contiguous acks (B4); `max_heap_size` per role (N3).

### L2b edge link (`lib/polianka/edge_link/**`, `lib/polianka/edge_store/**`, `lib/polianka_web/edge_socket.ex`, `lib/polianka/cli/**`, `bin/polianka`, `test/edge_link/**`, `test/cli/**`)
- Core side: Phoenix socket `/ws/edge` authenticated with the host pairing token (hello required, wire.json version current or previous), per-edge seq persisted in core.db, dedupe by event ULID, order by core per-topic seq, session ownership lease (core refuses events from a non-owner edge).
- Edge side: one wss client (lead adds `mint_web_socket` if you ask), durable bounded outbox in `edge.db` (SQLite, same NFS rules), text deltas coalesced (~50 ms or 4 KB, droppable under lag, final entries never dropped), resend from last ack with jitter, policy snapshot persisted (guard never waits on core; irreversible classes need a fresh core check), Lili's commands with idempotency keys and expiry (expired abort reported, not applied), partition banner state, lazy blob upload in resumable chunks.
- `polianka` CLI (escript or release command): `polianka topic` (start/resume a manager session, then exec `jcode --socket <daemon socket>`), `polianka attach <session>` (local; remote over ssh socket forward), `polianka topics`.

### L2c worktrees + builds (`lib/polianka/worktrees/**`, `lib/polianka/build_slots/**`, `lib/polianka/lifecycle/**`, `test/worktrees/**`, `test/build_slots/**`, `test/lifecycle/**`, `e2e/spawn_latency/**` worktree part)
- Spare pool: 1-2 per repo at main tip, built in the background after each land; spawn = `git worktree move` + branch at the same commit (~0.3 s); spares moved forward in the background; other bases via a background task (first file tool waits); recycle landed worktrees with their `target/`, cap the pool.
- Tracked-only dirty check (`git diff-index HEAD`), untracked scan cached in the background; commit and land as background tasks; per-repo git serialization (§13a).
- BuildSlots: K=4 per (repo, toolchain), lease the slot nearest the base commit (`CARGO_TARGET_DIR`), leases tied to monitors; sccache env (`RUSTC_WRAPPER`, `SCCACHE_DIR` in cache_dir, 30 GB, `CARGO_INCREMENTAL=0` for sccache builds) when sccache is installed, else skip with a log line; test-result cache keyed by (commit, command, toolchain).
- Lifecycle (§6.5): done → transcript as one zstd blob, scratch removed once posted files are in blobs; done + 7 days → deltas folded; archive → one segment per topic; jcode homes keep the last N sessions. Compaction job + test on a copy.

### L2d agent tools (`lib/polianka/tools/**`, `test/tools/**`)
- Polianka custom tools answered by Session.Server (L2a calls `Polianka.Tools.call(session_ctx, name, args)` with a 10 s budget, else a handle + wake, §13a), in §4.1 use order: hub_status, hub_send, hub_watch, hub_post, contact_parent, hub_worktree (→ L2c API), hub_spawn (→ Sessions + L2c spare), report_update, hub_spec, hub_result, then the rest of the schema's tool list minus `Generated.dropped_*`. Writes return at once with an edge ULID (outbox); reads come from the edge cache with its age; only a blocking ask and a cross-machine spawn wait for core.
- Tool schemas come from `polianka/protocol/schemas` via the generated bundle; argument validation with `Polianka.Protocol.validate/2`; golden tests against recorded TS tool results from the hub.db copy (`commands`/`events`).

### Lead
Edge.Supervisor wiring (Sessions, Worktrees, BuildSlots, EdgeLink, Watches), integration of lanes, `e2e/spawn_latency`, lane J land + deploy request to the manager, phase review spawn, commits.
