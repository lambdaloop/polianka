> Historical. The TS roots, `/ws/ext`, adopt and the runtime flag described below are retired; see docs/ts_free.md.

# Plan: Elixir takes over topic roots and session hosts

Status: draft for Lili's approval. Nothing live changes before she approves it.

## Where we are
- The hub (8442) is Elixir. The TS roots (`polianka-jcode.mjs`, one per topic) and the TS session hosts (`jcode-host.ts`, one per child) still run every session and connect over `/ws/ext`.
- Elixir already has, all tested in e2e on private daemons: `Session.Server` plus detached jcode daemons (they survive a node restart, and §5.3.1 reattach is live in jcode), the edge runtime (native topics: manager plus children, hub_* tools through ToolHandler, asks, kill, complete), guard + bwrap argv, worktree pool, BuildSlots, Pi.Conn plus the pi adapter (fake pi only).
- **Missing before a takeover:** the watch runner (`hub_watch` checks), the actions runner (`.pi/hub.json` deploy/restart with approval cards), jobs/subagent reporting from native sessions (bg tasks, swarm rows), adopting an existing TS session (its JCODE_HOME, jcode session id, model, access), TS-equal prompts and ledger card, and a real pi run.

## What moves
| Piece | Today (TS) | Elixir | Lane |
|---|---|---|---|
| Topic root (manager session, wakes, queued messages, ask routing) | jcode-root.ts, root.ts | edge runtime + Session.Server (manager role), prompts at TS parity | A root |
| Session hosts (one per child) | jcode-host.ts + SDK bridge | Session.Server + Jcode.Conn, adopting the existing JCODE_HOME and session id, so the conversation and credentials carry over | B adopt |
| Jobs / subagents (bg tasks, swarm workers, reconcile) | subagents.ts, jcode-map.ts | read jcode bg status + swarm state per session, emit subagent.* and subagent.reconcile | C jobs + watches |
| Watches (check every N, done/fail/progress, wake) | watch/runner.ts | Watches supervisor, MuonTrap checks with timeouts, wake into the session | C |
| Actions (deploy, restart, approval card, restart_hosts) | actions/runner.ts, actionsrt.ts | Actions runner: same hub.json schema, ask card, log, health check; no host restarts needed (daemons outlive) | D actions |
| Guard + sandbox + access grants | guard.ts, bwrap in host | Guard (pure) + Sandbox argv; grants from the projection | E guard |
| pi bridge | pi extension → ext | pi adapter → edge Local socket | F pi |

## Order
1. **Lanes A-F built in parallel** on the Elixir side, behind a per-topic flag `runtime = ts | elixir` (default ts). No live effect.
2. **Shadow guard:** replay recorded guard.decision events from the store through the Elixir guard: 0 mismatches (or each one explained) before any switch.
3. **Copy topic:** clone a small finished topic into a new topic id with copies of its session homes, run it on Elixir with the real model: manager turn, spawn a child, ask/answer, hub_watch, a dry-run action, a bg task across a node restart, complete. Checklist plus playwright check of its pages.
4. **First real topic: polianka** (Lili, 04:31, ask a_01M80RB2KPJ6JRN7EVTTSD9X8Z): switch between turns, use it for a while, check transcripts and jobs.
5. **The other topics one by one.** The jcode topic goes last: it hosts the manager and me, so the manager coordinates that switch.
6. pi topics after a real pi run on a copy topic.

## The switch, per topic (between turns)
1. Wait until the root and every child are idle (or with the reattach token, a busy daemon can be handed over: only if the e2e proves it on the copy topic).
2. Stop the TS root and hosts for that topic. Leave their daemons, JCODE_HOMEs and worktrees alone.
3. Set the topic flag to elixir. The Elixir edge starts a Session.Server per live session: same JCODE_HOME, `attach_session` with the saved jcode session id, the same model and access.
4. Check: each session is attached, the manager answers a ping turn, the jobs view matches.

**Expected downtime:** the hub stays up. Per topic, about 5-15 s with no turn running. Queued hub messages are kept and delivered after the switch.

## Rollback
- Per topic: flip the flag back to ts and relaunch the TS root (`polianka-jcode.mjs <slug> --headless`). The homes were never moved, and the hub is the same Elixir hub, so nothing needs to be copied back. About 10 s.
- Whole system: the TS rollback path was retired with the TS stack (no `bin/cutover`, no rollback stream).

## Tests (e2e, isolated pid namespace, private sockets)
- adopt: a TS-hosted session (copied TS ext, private jcode) switches to Elixir between turns; the conversation continues and the jcode session id is unchanged.
- watches: done/fail/progress/stall wake the session once; they survive a node restart.
- actions: an approve-card action runs once, is logged, health-checked; a node restart mid-action doesn't run it twice (idempotency key).
- jobs: bg task and swarm worker rows appear, finish and reconcile; nothing stale after a restart.
- guard replay: 0 mismatches against recorded decisions.
- pi: a real pi on a copy topic starts and resumes.
- copy-topic checklist (step 3) on the live hub.

## Workers (swarm, Claude, one lane each, no shared files; I integrate, review each lane with a second worker, then commit)
A root+prompts · B adopt · C jobs+watches · D actions · E guard replay · F pi. At most 2 concurrent cargo builds (only if jcode needs a change).

## Out of scope for now
Deleting the TS root and host code (that comes after a 3-day soak with Lili's approval). Native provider logins (adopted homes keep their credentials).
