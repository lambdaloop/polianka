# Migration window (architecture B6)

The migration window moves every topic from the live node to its own topic node in one step. This page is the
runbook for the window and for its rollback, before and after the topic nodes were used.

Nothing here runs by itself. The window needs `migration_window_enabled = true` in the node config (default false).
`status` and `window --dry-run` always work and change nothing.

## Running it

```
bin/polianka-migrate node-setup [--dry-run]
bin/polianka-migrate status [--json]
bin/polianka-migrate window --dry-run [--wait 10m] [--ignore-tuis]
bin/polianka-migrate window [--wait 10m] [--ignore-tuis] [--time-budget 45m] [--resume]
bin/polianka-migrate rollback [--dry-run]
```

Run it from a plain shell, never from a topic: the command refuses (exit 2) when `POLIANKA_TOPIC`,
`POLIANKA_SESSION`, `POLIANKA_JCODE_MANAGER_TOPIC` or `JCODE_SESSION_ID` is set, or when a parent process is a jcode
or a topic node. The script runs `Polianka.Migrate.CLI.main/1` in the live node through rpc and streams the journal
lines. If the script is killed the window keeps its state in the catalog and `--resume` continues it.

## Once before the first window: `node-setup`

`bin/polianka-migrate node-setup` prepares this machine for topic nodes and moves no topic. In the live node it turns
the hub side of the topic link on (`topic_link_enabled`, and starts the `TopicLink.Hub` child that a boot with the flag
off does not have), mints the host token for this machine's name unless the file already holds a valid one, and writes
`<topics dir>/node.env` (0600): `POLIANKA_HUB_URL`, `POLIANKA_HUB_TOKEN`, `POLIANKA_NODE_HOST` (the name the catalog
will use), and the jcode home, binary, worktrees folder, repo and edge name of the live runtime, so a node runs
sessions the way the live node did. `bin/polianka-node` reads that file as data (listed keys only, never run, the
caller's environment wins). Run it again at any time, a valid token is kept; `--dry-run` lists the steps and settings.
The flag does not survive a restart unless the unit has `POLIANKA_TOPIC_LINK=1` (the unit file sets it; it takes
effect at the next unit install and restart).

The preflight then checks it: the launcher `bin/polianka-node` is executable (the script passes its own path, the
node's environment has no PATH to it), the tools it needs exist (jq, flock, timeout, setsid, nc or socat), `node.env`
is complete with the right machine name and an existing jcode home, and the hub link is on, the Hub runs and the token
is valid for this machine.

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

`rollback` picks its path from the catalog row.

**Before any use** (state `exporting`, `flipped` or `smoke`, and the automatic undo of a failed phase): this epoch's
export is deleted. After the flip it first checks that every `topic.db` still ends at the head recorded at the drain
(nothing was appended), then ONE catalog transaction gives every owner back to `live` with the window row
`rolled_back`; the marks, the registry entries and the dirs go, and the hub thaws. A topic whose `topic.db` moved on
answers `{:used, ids}` and changes nothing.

**After use** (state `done` or `rolling_back`): the steps are `r_freeze`, `r_stop`, `r_catch_up`, `r_restore`,
`r_flip`, each with a catalog row `rolling_back`, fault points `before:`/`after:` and journal lines, and each can be
run again after a crash or a failure (the hub stays frozen until it finishes).

| Step | What happens |
|---|---|
| r_freeze | the hub is frozen again, the inbox clock stops |
| r_stop | every node is asked to stop through its cli.sock (`bin/polianka-node stop`, never a signal) and must answer `down`; daemons keep running and the next pjcode adopts them |
| r_catch_up | the hub replica must hold every event of every `topic.db`: it waits `ack_ms` (30 s) for the link, then reads what is missing from `topic.db` itself (same replica path: order and event ids kept) |
| r_restore | blobs the nodes created are checked (sha256 of the stored bytes: a corrupt or missing one fails the rollback) and hardlinked into the hub blobs dir with an index row; each topic's session rows, settings, autonomy slice and applied commands go back to the live runtime; commands still waiting in the inbox keep their ids and are listed in the journal; topic dirs the window did not move (a topic made on a node while offline) are listed and kept |
| r_flip | ONE catalog transaction: every owner `live`, window row `rolled_back`; marks and registry entries removed; each topic dir renamed to `<id>.used-<epoch>` (never deleted, and the next window can start); the hub thaws |

A directory under the topics dir is only ever deleted when its `export.json` carries this window's epoch, and never
after use.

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

## Rehearsal on copies

`scripts/migrate-rehearsal.sh` runs the whole window, every fault point and the rollback after use on COPIES of the
data, in a test BEAM (`test/migrate/rehearsal_test.exs`, tag `real_copy`, never part of the normal suite). Inputs are
two snapshots taken inside the live node (`mix polianka.snapshot DEST` for the hub store, `Live.runtime_snapshot/1`
through rpc for `runtime.db`): the harness never opens a live file, refuses any path under the live data dir, sets
every session row of the COPY to `complete` with no run dir (so nothing can reach a real daemon) and closes nothing.

```
scripts/migrate-rehearsal.sh prepare DIR CORE_SNAPSHOT RUNTIME_SNAPSHOT [LIVE_BLOBS]
REHEARSAL_RELEASE=<scratch release bin/polianka> REHEARSAL_NODE_BIN=bin/polianka-node \
  scripts/migrate-rehearsal.sh run DIR OUT      # detached; OUT/table.md, OUT/done
scripts/migrate-rehearsal.sh status OUT
```

Cases: 1 preflight and the TUI check, 2 a clean window (totals equal the inventory of the copy, every topic verified,
window time and seconds per phase), 3 use of the nodes simulated then the rollback after use, 4 a fault at every
point of the window (kill, then resume or roll back, never mixed owners) and a failing topic export, 5 a time budget
that runs out. `REHEARSAL_CASES=1,2` runs some, `REHEARSAL_FIXTURE=1` builds a small copy to try the harness.

### Measured on a copy of the live data (2026-12-04)

Full copy: 17 topics, 1,659,311 events, 2.3 GB of blobs copied (the harness copies, the real window hardlinks).
Clean window 1606 s (about 26.8 min): freeze 0.0 s, close 0.0 s, drain 4.3 s, export 1597.0 s, flip 0.1 s, smoke
4.7 s, thaw 0.0 s. The largest topic alone has 835,536 events. Export is 99% of the window and scales with events.
The default `--time-budget` of 45 min is about 1.7x the measured export: raise it to 60 min if the data grows by
more than half before the window. Reduced copy (the 3 largest topics emptied in the copy, 14 topics, 435,618
events): clean window 34.8 s, rollback after use 1.1 s, a kill at each of the 13 window points always ended all-live
or all-moved, a failing topic export removed every new dir, an exhausted time budget aborted before the flip.
The runtime snapshot is taken with VACUUM INTO inside the node: read-only but concurrent with its writer.

## The hub without the edge role

Once every topic runs on its topic node the hub hosts no session: `rel/polianka-elixir.service` runs it with
`POLIANKA_ROLE=core` (before: `core,edge`). The live unit is a copy of that file: install it with
`cp rel/polianka-elixir.service ~/.config/systemd/user/ && systemctl --user daemon-reload`, then restart. Check the
release first with `scripts/hub-core-only-check.sh`: it boots it with role core on a scratch data dir and a free
loopback port and passes when `/health` lists only `core` and a `/ws/topic` smoke hello gets a `welcome`.

Back out: a drop-in `~/.config/systemd/user/polianka-elixir.service.d/role.conf` with `[Service]` and
`Environment=POLIANKA_ROLE=core,edge`, `systemctl --user daemon-reload`, restart. The data does not change either way. After B10
the back-out brings back the hub's machine services (worktrees, build slots, broker, egress) but no in-node session
link (`EdgeLink.Local` is deleted): sessions run on topic nodes only.
