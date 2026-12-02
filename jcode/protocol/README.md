# jcode supervisor protocol v1

Wire format between the jcode Rust server, the jcode Elixir parent and the
polianka host. The schema is the source of truth: `supervisor.v1.schema.json`.

- Channel A: Rust server <-> jcode Elixir parent (one per jcode server).
- Channel B: jcode Elixir parent <-> polianka host.

## Framing

One JSON object per line (NDJSON, `\n` terminated, UTF-8), at most 1 MiB per
frame. Every frame has `v` (1) and `kind`:

- `req`: `id`, `type`, `body`. The receiver answers with exactly one `res`.
- `res`: `id` (the request's), `ok`, then `body` when `ok` is true or
  `error` `{code, message}` when false. A response has no `type`: the
  receiver knows it from the request id.
- `ev`: `type`, `body`. Fire and forget.

Unknown fields are ignored by both sides, so fields can be added without a
version bump. Removing or retyping a field needs `v` 2.

## Messages

| type | channel | direction | shape |
|---|---|---|---|
| `hello` | A,B | rust->elixir (A), jcode->host (B) | req/res |
| `session.open` | A | rust->elixir | req/res |
| `session.close` | A | rust->elixir | req/res |
| `session.update` | A | rust->elixir | req/res |
| `session.stop` | A | elixir->rust | req/res |
| `server.shutdown` | A | rust->elixir | req/res |
| `task.start` | A | rust->elixir | req/res |
| `task.status` | A | rust->elixir | req/res |
| `task.output` | A | rust->elixir | req/res |
| `task.wait` | A | rust->elixir | req/res |
| `task.cancel` | A | rust->elixir | req/res |
| `task.list` | A | rust->elixir | req/res |
| `task.progress` | A | elixir->rust | event |
| `schedule.create` | A | rust->elixir | req/res |
| `schedule.cancel` | A | rust->elixir | req/res |
| `schedule.list` | A | rust->elixir | req/res |
| `deliver` | A | elixir->rust | req/res |
| `reload.begin` | A | rust->elixir | req/res |
| `reload.cancel` | A | rust->elixir | req/res |
| `ping` | A | elixir->rust | req/res |
| `jcode.stop` | B | host->jcode | req/res |
| `work.list` | B | host->jcode | req/res |
| `jcode.state` | B | jcode->host | event |
| `session.opened` | B | jcode->host | event |
| `session.closed` | B | jcode->host | event |

Background tasks: jcode Rust stays the single writer of task status files; Elixir owns the task process, the output trailer and the delivery queue (outbox).

`deliver` results `accepted`, `duplicate` and `session_gone` ack the event. `held` means the session is not open in
jcode Rust (for example right after a reload, before a client resumes it): Rust finalized the task status file but
did not publish the completion. Elixir keeps the event queued and marked held, does not resend it on its own, and
sends it again with `redelivery: true` when Rust sends `session.open` for that session (after the reply) and after
every accepted `hello` that lists the session as open. A `redelivery` deliver publishes the completion if the
session is open (`accepted`) and is answered `held` again otherwise. Held events of a closed session (also through
the close cascade) and holds older than `JCODE_SUPERVISOR_HOLD_MS` (default 24 h) are dropped. `held_events` in
the `hello` reply counts every queued event, held or not.

`hello` has two variants (`role` = `rust` on channel A, `jcode` on channel B).
`x-messages` in the schema maps every type to its body definitions.

## Fixtures and drift checks

`fixtures/` holds one example frame per message (and variant) plus
`error.res.json`. Both implementations test against them:

- Rust: `crates/jcode-supervisor-protocol` (`cargo test -p jcode-supervisor-protocol`).
- Elixir: `elixir/jcode_protocol` (`mix test` in that folder).

Each suite checks that every fixture validates against the schema, that it
round-trips through the typed codec, and that the message list in the schema,
the fixtures and the code agree. Adding a message means: schema `$defs` and
`x-messages`, a fixture, then the Rust and Elixir types. A missing piece fails
both suites.

Only this JSON Schema subset is used: `type`, `properties`, `required`, `enum`,
`const`, `items`, `$ref`, `oneOf` (`description` is an annotation).

## Swarm tree and close cascade

- `session.update` (Rust -> Elixir, reply `{}`) records swarm facts about a
  session: `spawned_by`, `model`, `effort`, `spawn_mode`, `label`. Fields given
  are merged into the session entry; an unknown `session_id` creates the entry.
  `session.open` of a known session keeps its stored fields. The tree survives a
  reload: the new generation's `hello` `sessions` list keeps the entries (and
  their `spawned_by`) of the sessions it names.
- `session.close` of X: Elixir finds the live sessions spawned by X, directly or
  transitively through `spawned_by`, and sends `session.stop {session_id,
  reason: "parent_closed"}` for each, deepest first (then by session id),
  without waiting for the replies (a missing reply after 5 s or an error is
  logged; `stopped: false` means the session was not live). X and those
  sessions leave the table and every running background task of them is
  cancelled like `task.cancel` (TERM, KILL after 2 s, `task_done` with state
  `cancelled`). Other sessions and their tasks are untouched. A later
  `session.close` from Rust for a session already stopped this way is
  answered but not re-reported.
- Channel B: `session.opened` carries the stored swarm fields. A
  `session.update` re-emits `session.opened` with all stored fields (the host
  treats it as an upsert). Each stopped worker gets `session.closed` with
  `reason: "parent_closed"`. `work.list` adds `sessions` (`SessionInfo`, sorted
  by id, filtered by `session_id` when given).

## Scheduled tasks

jcode Rust stays the owner of schedule content on disk; Elixir only owns the timer.

- `schedule.create {session_id, schedule_id, at, task, target, priority}` arms a timer and replies
  `{next_fire_at}` (the `at` given). It is idempotent by `schedule_id`: the same body is a no-op,
  a changed body cancels the old timer and arms the new one. Only `at` (RFC 3339) is supported:
  `every`, a missing `at` or an unparsable `at` is refused with `bad_request`. An `at` in the
  past fires at once.
- `schedule.cancel {schedule_id}` replies `{}`, also for an unknown id (cancel is idempotent, so a
  Rust resync never has to tell "already fired" from "never created").
- `schedule.list {session_id?}` replies `{schedules}` from the armed timers, soonest first.
- When a timer fires Elixir drops the schedule and queues `deliver {event_id:
  "schedule_fired-<schedule_id>", session_id, kind: "schedule_fired", wake: false, payload:
  {schedule_id, at}}` in the same outbox as `task_done`: sent at least once, kept across a Rust
  reload and sent again after the next accepted `hello`. `accepted`, `duplicate` and `session_gone`
  ack the event; `held` does not apply.
- `session.close` (and the close cascade) does not drop a session's schedules: the schedule
  belongs to the stored session and still fires after it is closed.
- Timers live in the Elixir VM, so they survive a Rust reload. They are not persisted to disk: on
  an Elixir restart they are gone, and Rust re-sends `schedule.create` for its pending schedules
  after every `hello`.
- Channel B: `work.list` adds `schedules` (same `Schedule` shape, filtered by `session_id`).

## Reload marker

jcode clients wait on a reload by reading `<runtime_dir>/jcode.reload` (written by jcode Rust: `starting`, then
`socket_ready`, or `failed` with a `detail`; `starting` with a dead pid reads as failed). Under supervision the
old Rust process hands its `starting` marker to the supervisor (`pid` = `JCODE_SUPERVISOR_PID`, set by jcode
Elixir in every generation's env) right after `reload.begin` is accepted and before it exits 0. The next
generation treats a marker with its supervisor's pid as its own and advances it to `socket_ready`. jcode Elixir
writes the marker only when a reload fails (the new binary cannot start, exits before its `hello`, or sends no
valid `hello` in time): `phase: "failed"`, its own pid, the request id and hash kept, and the reason in `detail`.
Plain (unsupervised) jcode has no `JCODE_SUPERVISOR_PID` and behaves as before.

## Default and rollback

The supervisor is installed by default next to each deployed jcode build (`scripts/deploy-jcode.sh`). To run without it:
`JCODE_NO_SUPERVISOR=1` at run time, or deploy with `JCODE_SUPERVISOR_INSTALL=0`. Plain jcode keeps background tasks and
reload. Recovery steps: `jcode/docs/SUPERVISOR_RECOVERY.md`.

## Notes

- Every `hello` body carries `role` (requests and responses). protocol.md's
  hello response example omits it; the schema requires it so the two `oneOf`
  variants are told apart without guessing.
- Channel B is opt-in. The jcode Elixir parent connects out to the unix
  socket in `POLIANKA_HOST_SOCK` only when that variable is set, after the
  first Rust `hello` (so `build_id` and `rust_pid` are known). Its `hello`
  carries `token` from `POLIANKA_HOST_TOKEN` (optional, omitted when unset),
  `topic_id` from `POLIANKA_TOPIC_ID` and `hub_session` from
  `POLIANKA_HUB_SESSION`. On a refused hello or a dropped connection it
  reconnects with backoff 1, 2, 4 ... 30 s; host failures never stop jcode.
  Events are dropped while disconnected (the next `hello` carries the current
  sessions, then a `jcode.state` event the current state).
  `POLIANKA_HOST_SOCK` and `POLIANKA_HOST_TOKEN` are removed from the Rust
  server and task environments.
- `jcode.stop` is answered only after every task and the Rust server have
  exited; the parent then exits 0.
- Bad lines: the Rust `decode_line` returns an error for that one line and the
  reader may skip it and continue; the Elixir `Lines` buffer returns the error
  to the caller, which decides. Oversize (over 1 MiB) is an error on both sides.

