# Migration window (architecture B6)

The migration window moves every topic from the live node to its own topic node in one step. This page is the
runbook for the part that exists today: preflight, freeze, close, drain and seal. The data plane (export, flip, smoke
boot, unfreeze) lands in the next slice and the window stops with `not_built` until then, which aborts and thaws.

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
| export, flip, smoke, unfreeze | next slice | `not_built` abort |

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
