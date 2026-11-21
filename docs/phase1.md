# Phase 1: core store, importer, topic server (lanes and interfaces)

Spec: §3.2, §6.1-6.3, §6.5, §11 phase 1, §13a. Plan row "1 Store, importer, Topic.Server".
Reference: the Python hub `../polianka/hub/src/polianka_hub` (reduce/, ingest/ws.py, eventlog.py, db/migrations)
and `var/import/hub.db` (a COPY of the live hub db; read only, never the live file in /nvme1).

## Lanes (each owns its files; nobody edits another lane's files)

| Lane | Owns | Done when |
|---|---|---|
| L1a store | `lib/polianka/event_store/**`, `lib/polianka/blobs.ex`, `lib/polianka/import/**`, `lib/mix/tasks/polianka.import.ex`, `test/event_store/**`, `test/import_test.exs` | tests below pass; `mix polianka.import var/import/hub.db` builds `var/data/core.db` + blobs |
| L1b projections | `lib/polianka/projection/**`, `test/projection/**`, `test/import_parity_test.exs` | parity test passes on the hub.db copy |
| L1c topic + ingest | `lib/polianka/topic/**`, `lib/polianka/export_view/**`, `lib/polianka_web/ext_socket.ex` (+ a route line in router/endpoint, coordinated with the lead), `test/topic/**`, `e2e/one_topic/**` | a copied TS root runs one topic against :8452 |
| lead | everything else (application tree, session/, configs, docs) | integration, review fixes |

Build isolation: each lane compiles with its own `MIX_BUILD_ROOT=_build_<lane>` (deps are shared and already fetched; never run `mix deps.get`/`deps.update`).

## Interfaces

### Event (all lanes)
A map with string keys, as stored:
`%{"id" => ulid_or_hub_id, "topic" => t, "seq" => n, "node" => node_or_nil, "gen" => gen_or_nil,
  "ts" => iso8601, "received_at" => iso8601, "type" => type, "class" => class, "takeaway" => s_or_nil,
  "origin" => "ext"|"hub"|"snapshot"|"elixir", "v" => version, "payload" => map}`
`payload` is already upcast to the current version (`Polianka.Protocol.Upcast.upcast/3`) when read.

### Polianka.EventStore (L1a)  — one GenServer per database file, under Core.Supervisor
- `start_link(path: p, name: n)`; refuses to start if another live core holds the lease
  (`lease` row: owner host+pid+boot id, heartbeat every 5 s, stale after 30 s). NFS lock held after a
  crash: retry with "store locked by <host> since <t>", never delete the lock.
- PRAGMAs: `locking_mode=EXCLUSIVE` (before WAL), `journal_mode=WAL`, `synchronous=FULL`.
- `append(store \\ EventStore, topic, [event_without_seq], timeout \\ 5000) :: {:ok, [seq]} | {:error, :timeout | :full | :read_only | term}`
  idempotent on `"id"` (an existing id returns its seq, never a new row); per-topic seq assigned in the writer;
  group commit (batch whatever is queued, cap 500 events or 20 ms). The SQL runs in the writer only;
  reads use a separate read-only connection in the caller's process (`Polianka.EventStore.Reader`).
- `read(topic, after_seq, limit)`, `stream(topic \\ :all, fun)`, `last_seq(topic)`, `topics()`.
- `checkpoint_put(topic, seq, term)` / `checkpoint_get(topic) :: {seq, term} | nil` (term via :erlang.term_to_binary, zstd if available).
- `entity_put(kind, id, topic, map)` batched like events; `entity_get(kind, id)`, `entities(kind, topic)`.
- Disk: free-space check every 60 s (<5 % warn, <1 % `:read_only` for new spawns, events keep flowing);
  `SQLITE_FULL` → read-only + banner via `Polianka.Health`, never a crash loop.
- Backups: every minute new events → `var/data/segments/<yyyymmddHHMM>-<firstrowid>-<lastrowid>.jsonl.zst` (or `.jsonl.gz` if no zstd
  lib; say which); nightly online backup (`sqlite3_backup` in steps of 1000 pages, yielding) into `var/data/backups/`.
  Restore = replay segments into an empty store; test compares counts and per-topic last seq.
- Blobs: `Polianka.Blobs.put(bytes) :: {:ok, sha256_hex}`, files at `var/data/blobs/ab/cdef...` (content addressed),
  index row in core.db.

### Importer (L1a)
`Polianka.Import.run(hub_db_path, store)`: copies events in rowid order with original ids/ts, upcast, origin kept;
keeps only the LAST `node.snapshot` per node; skips the §4.2 dropped types (`Polianka.Protocol.Generated.dropped_events`);
blobs table → blob files; transcript_entries kept as their own kind (they are hub data the events don't carry).
Resumable (delta import by last imported rowid) for the cutover's final delta.

### Polianka.Projection (L1b) — pure
- `Polianka.Projection.new() :: state`, `apply(state, event) :: state`, `rows(state, table) :: [map]`.
- State mirrors the hub's read tables touched by reducers (sessions, topics, asks, results, posts, ledger_entries,
  reports, report_blocks, proposals, watches, intents, worktrees, subagents, inbox_items, ... : find them from the
  Python reducers in reduce/, reports.py, subagents.py, ledger/, proposals.py, watches/, inbox/, ...). §4.2 types are not ported.
- `test/import_parity_test.exs`: reduce every event of the hub.db copy (in rowid order, upcast) and compare
  rows with the copy's tables, column by column, per table; list every mismatch class with counts.
  Parity = 0 mismatches, or an explicit, justified allow-list (e.g. columns written by hub-side code that is
  not event-driven, like presence pings or UI drafts).

### Polianka.Topic (L1c)
- `Topic.Supervisor` per topic (own restart budget 5/60 s → topic marked errored, never escalates) → `Topic.Server`
  (single writer of that topic): loads checkpoint + replays from EventStore, keeps `Projection` state, appends events,
  publishes on `Polianka.PubSub` topic `"topic:" <> id`, writes entities in batches. `max_heap_size` set.
- `/ws/ext` compatible endpoint (`PoliankaWeb.ExtSocket`, wire.json frames, same handshake/acks/commands as
  `ingest/ws.py`), so an unmodified TS root (`../polianka/ext`, copied) can run a topic against :8452.
- Export view: ledger, specs, results, reports as markdown under `var/export/<project>/` (read-only for agents).
- e2e `e2e/one_topic`: copy of the TS stack with its own data dirs + `PI_HUB_URL=ws://127.0.0.1:8452`; the root
  opens a topic, spawns one child (fake LLM, private jcode sockets, JCODE_TEST_SESSION=1), an ask is created and
  answered from the Elixir side, events land in core.db, projections show the session and the ask.

## Rules for every lane (§13a)
explicit timeouts on every call; no file/git/SQL work in a shared process loop other than the store writer's own
SQL; idempotency keys on appends; bounded queues; never touch live TS files or the live hub db; commit nothing
yourself (the lead integrates and commits).
