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

