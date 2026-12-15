# Deploy, hot reload, restart, rollback

> Hot reload vs restart, the deploy scripts, after-deploy checks, rollback, data safety. Budget: 1500 tokens.

The running hub is the systemd user unit `polianka-elixir` on the release `var/releases/current` points at.
Builds and releases live on node-local disk (`/nvme1/<user>/polianka-build/elixir`, `scripts/build-env.sh`),
because a release build on NFS took 60-200 s. Sessions never run these scripts themselves: they ask the
manager, who runs the hub action (`hub_action deploy <sha>` / `hot-reload-polianka-elixir`) on a commit that
is **on main**.

## The three scripts

| Script | What it does | When |
|---|---|---|
| `scripts/hot-reload.sh [commit]` | build a release, switch `current`, load changed modules into the running node, watch it 20 s | default for every landed change |
| `scripts/restart.sh [commit]` | restart the unit on `current` (building first if needed), wait for `/health`, roll back to the previous release when unhealthy | when hot reload refuses, or by hand |
| `scripts/deploy.sh [commit]` | build and copy a release to `var/releases/<sha>-<time>` and switch `current` (no restart in the default `systemd` mode; `PE_DEPLOY_MODE=build` only builds) | used by the two above, and by tests |

All three refuse (exit 5, nothing built) when the checkout has changed tracked files or untracked source
files, because the release is named by HEAD and must be exactly HEAD. The commit must be on main; the
checkout is detached at it while it builds. When the build ends (any exit), the checkout goes back to main if main still
contains that sha and the tree is clean; otherwise it stays detached at the built sha and the log says why
(`pe_reattach_main` in `scripts/build-env.sh`).

## Hot reload or restart: who decides

`scripts/hot-reload.sh` falls back to `scripts/restart.sh` (through `restart-finish.sh`, detached, so it
survives the node stopping) when a live load is not safe. The decision is pure code in
`Polianka.HotLoad.Decide` (`lib/polianka/hot_load/decide.ex`):

- **before the load** (refuse, restart instead): dependencies, runtime config, `vm.args`/`env.sh` or ERTS
  changed; the application callback or a supervisor changed; a process module's `@vsn` changed; old code
  still running; a struct a changed module defines has different keys from the structs live processes hold
  (that would crash later with KeyError / BadStructError) and the process module does not handle it in
  `code_change/3`.
- **after the load** (`Polianka.HotLoad.Watch`, `--watch-seconds`, default 20): a BadFunctionError (stale
  closure), KeyError / BadStruct (old state shape), `undef` in a loaded module, a failed `/health` probe or a
  burst of errors restarts the node.

Every decision and its reason goes to `var/hot-reload.log`. `--check` builds and compares only;
`--no-restart` prints why a restart is needed and exits 3; `--dry-run-watch FILE` replays a watch verdict over
a log file without touching the node. Before the hub, it loads the running topic nodes through
`scripts/node-hot-load.sh` (`docs/topic-node.md`, "Hot reload"); a node that needs a restart is followed by `scripts/node-follow.sh`: it restarts that node onto NEW when the node is idle, or mid-turn once a live session has run for `POLIANKA_FOLLOW_GRACE` seconds (default 20), and records its state (see `docs/topic-node.md`, "Hot reload"). Sessions are detached daemons: they survive the stop and resume on NEW.

A node restart does not abort turns: jcode daemons are detached and sessions reattach (see
`docs/architecture.md` §5). It does cost about a minute of a degraded UI while topics boot (4 at a time)
and sessions reattach (5 per 100 ms). So prefer changes that hot-load.

## Rules that keep a change hot-loadable

- Long-lived state holds MFAs or data, never closures (`docs/hot-load-audit.md` has the per-module verdicts).
- Process state is a struct with defaults and `@vsn`; when its keys change, bump `@vsn` and handle the old
  shape in `code_change/3`. `mix polianka.state_shapes --check` (in `mix safety` and `scripts/ci.sh`) fails
  when a struct changes without a bump, and `test/upgrade` loads captured live states (`mix upgrade.capture`
  writes `test/upgrade/states/*.term` from the running release).
- Never `%{st | new_key: v}` on a key an older state may lack.
- Tasks run under `Polianka.Tasks` (`async_nolink`) with a timeout, so a purge two loads later kills only
  tasks already past their deadline.
- A new dependency, supervisor child or runtime config key means a restart. Say so in the commit and the
  summary ("needs node restart"), so the manager picks `restart.sh`.
- `scripts/hot_upgrade_check.sh` (`PREV_REF=<ref>`) builds a previous commit, starts its real tree with
  state, loads the current beams through the same `hot_load.exs` and checks nothing died. Run it before
  landing a change to a stateful process.

## A new release needs its runtime deps in prod

`test/release/runtime_deps_test.exs` (in `mix safety`) checks that every module a release calls at runtime
is in the release's runtime application closure. It was added after a hub outage where `lib/` called
`Jason`, which is only present in dev and test (brought in by credo, sobelow, mox), so the release raised
`UndefinedFunctionError` (4b8a20eb). Tests pass in that case because dev/test deps are loaded.

## After a deploy

1. `curl -s localhost:8442/health` (or `scripts/restart.sh --check`): store, backups, warming, queues.
2. Read the end of `var/hot-reload.log` for the decision (loaded live or restarted, and why).
3. Check the change in the UI: `scripts/live_ui_check.sh`, `click_check.sh`, `overlap_check.sh`,
   `broken_images.sh` (pixi `web` env, helpers in `scripts/shots.py`) with a read-only cookie from
   `hub_view_cookie`.
4. Sessions running an older jcode build: the hub action `relaunch-stale-sessions`
   (`scripts/relaunch-stale.sh false`) restarts each one once its run is idle.

## Rollback

`scripts/restart.sh` rolls back to the previous release when the new one fails its health check. To go back
by hand: `scripts/restart.sh <older sha on main>`. Releases are kept in `var/releases/`.

## Data safety

- Never open the live `core.db` with sqlite3 or any outside reader: it can block the writer. Take a copy
  with `scripts/db-snapshot.sh [DEST]` (online `VACUUM INTO` inside the node).
- `mix replay.check --dir COPY` and `mix read.bench --db COPY` work on copies only and refuse the live dir.
