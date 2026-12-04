# Migration window (architecture B6)

The migration window moves every topic from the live node to its own topic node in one step. This page is the
runbook for the window and for the rollback of a window that was not used yet. The rollback after use is the next slice
(`rollback` on a window that reached `done` answers `cannot_rollback`).

Nothing here runs by itself. The window needs `migration_window_enabled = true` in the node config (default false).
`status` and `window --dry-run` always work and change nothing.

## Running it

```
bin/polianka-migrate status [--json]
bin/polianka-migrate window --dry-run [--wait 10m] [--ignore-tuis]
bin/polianka-migrate window [--wait 10m] [--ignore-tuis] [--time-budget 45m] [--resume]
bin/polianka-migrate rollback [--dry-run]
```

Run it from a plain shell, never from a topic: the command refuses (exit 2) when `POLIANKA_TOPIC`,
`POLIANKA_SESSION`, `POLIANKA_JCODE_MANAGER_TOPIC` or `JCODE_SESSION_ID` is set, or when a parent process is a jcode
or a topic node. The script runs `Polianka.Migrate.CLI.main/1` in the live node through rpc and streams the journal
lines. If the script is killed the window keeps its state in the catalog and `--resume` continues it.

## Phases

| Phase | What happens | Failure |
|---|---|---|
| preflight | all topics at once, all or nothing, nothing is changed | prints every blocker per topic, no window row is written |
| freeze | one global server-side freeze: every start, attach, renew, spawn and restart is refused; stop, close and kill still run | abort and thaw |
| close | `close_topic` per topic with cause `migration_window` through the normal stop path, never a kill | abort and thaw when a session does not stop within 60 s |
| drain | edge outbox acked and the topic head stable over two reads 250 ms apart; the head seq of each topic is recorded; then the window is sealed so topic writes are refused | abort and thaw |
| export | snapshot of the hub store (the pre-flip backup) and of `runtime.db`; each topic is exported into a staging dir, 4 at a time inside `--time-budget` (default 45 min), verified (event digest, boundary parser, portable projection hash, counts, blobs); blobs are hardlinked, nothing is rewritten; only when every topic passed are the dirs renamed to `<topics dir>/<id>`, the pending `_cmd:<edge>` commands re-enqueued in the hub inbox with their original ids; rows with no topic fail the phase (`unassigned.json`) | delete this epoch's dirs, supersede the re-enqueued commands, abort and thaw |
| flip | one catalog transaction: every owner row `topic_node` (home, epoch, slug, folder) together with the window row `flipped`; then the `:moved` marks and the registry `index.json` | nothing changed, thaw |
| smoke | `bin/polianka-node smoke <id>` per topic (4 at once): read-only boot, head equals the drained head and the hub replica, schema is current, `topic.db` byte-identical before and after | give every owner back (below), abort and thaw; `--keep` leaves the hub frozen and the topics moved instead |
| thaw | window row `done`, hub thawed, inbox deadlines extended by the window length, journal table (per topic events and head, seconds per phase, total window time) | |

## Rollback

`rollback` on a window in state `exporting`, `flipped` or `smoke` (and the automatic undo of a failed phase) deletes
this epoch's export. After the flip it first checks that every `topic.db` still ends at the head recorded at the drain
(nothing was appended), then ONE catalog transaction gives every owner back to `live` with the window row
`rolled_back`; the marks, the registry entries and the dirs go, and the hub thaws. A topic whose `topic.db` moved on
answers `{:used, ids}` and changes nothing: that is the rollback after use. A directory under the topics dir is only
ever deleted when its `export.json` carries this window's epoch.

Preflight checks: hub reachable, every topic local, `strict_no_autostart` on, topics dir on the same filesystem as the
data dir and on a local disk, free space of 120% of core.db, release pinned, `pjcode --version` at least 2, a core.db
backup younger than 6 h, no session starting, no child process of a session still running in its run dir, no live TUI
(fresh presence file of a live pid, or a lease). `--wait` rechecks every 5 s. `--ignore-tuis` downgrades only the TUI
items: they are closed by the window anyway.

## State and journal

The catalog row `migration_window` (bucket `hub:owners`) holds `state` (idle, preflight, frozen, closing, draining,
exporting, flipped, smoke, done, rolling_back, rolled_back, aborted), `epoch`, `since_ms` and per-topic steps. The row is
written before the journal line it describes. The journal is `$POLIANKA_DATA/migration/<epoch>.log`, one JSON line per
event, mode 0600, synced at every phase edge.

The in-memory window record (owner module `Polianka.Topic.Owner`, `window/0`) is rebuilt at boot by
`Polianka.Migrate.Freeze.restore/1` from the catalog row. That boot child needs a node restart to exist, so run the
window only on a node started after the release that carries it.

## Fault injection

`POLIANKA_MIGRATION_FAULT="before:close=exit,after:drain=fail,topic:close:t_x=hang"` makes the named point exit, fail,
raise or hang. It is ignored unless `migration_window_enabled` is on. Points are `before:<phase>`, `after:<phase>` and
`topic:<phase>:<id>`. A run killed at any point leaves a resumable row and never two owners.

## What the window never does

It never sends a kill signal. A test greps `lib/polianka/migrate/` for `kill`, `pkill`, `Process.exit(_, :kill)` and
`System.cmd("kill"`. A session that does not stop stops the window.

While a window is open, web commands to a live-owned topic fail fast with "migration window in progress since HH:MM
(UTC)" instead of waiting, and a TUI heartbeat that gets this answer stops itself and prints it
(`bin/polianka-leave`).
