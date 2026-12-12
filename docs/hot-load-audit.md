# Hot-load audit (R6)

> Per-module hot-load verdicts (closures, state shapes) behind the hot-reload gate. Budget: 3300 tokens.

A hot load must never break a running process. Two failure modes were audited for every
long-lived process (GenServer / gen_statem) in `lib/`:

- **(a) local funs in state.** `fn ... end` and `&local/arity` create a *local* fun bound to
  the module version that built it. After two loads of that module the old code is purged and
  calling the fun raises `:badfun` (or the process is killed by the purge). Fix: external
  captures `&Mod.fun/arity` or `{m, f, a}`, which resolve by name at call time.
- **(b) struct state shape.** A struct value keeps its old keys after a load. New code that
  reads a field added since then crashes (`KeyError` / `BadStructError`). Fix: `code_change/3`
  that rebuilds the struct (`struct(Mod, Map.from_struct(old))` fills new fields with their
  defaults), or `Map.get` with a default. `Polianka.HotLoad.Decide` already refuses a load that
  changes struct keys held by a process without `code_change/3`, so `code_change/3` must
  actually fill the new fields.

Checked by `test/hot_load/state_shape_test.exs`: it runs `init/1` with typical opts for every
process whose init is cheap and asserts no local fun is reachable in the state, tests the
struct `code_change/3` clauses, and fails when a new process module appears in `lib/` that is
neither checked nor listed as an exception.

## Verdicts

| Process | Funs in state | Struct / code_change | Verdict |
|---|---|---|---|
| `Polianka.Actions.Server` | deps from `Actions.Defaults.deps/0` (external) | map | OK (tested) |
| `Polianka.Admission` | none | map | OK (tested) |
| `Polianka.Broker` | defaults for deliver/grants/create_grant/emit were `fn`; prod `Glue.broker_opts` external | map | **fixed**: defaults `&Broker.ok2/2`, `&Broker.none1/1` (tested both) |
| `Polianka.BuildSlots.Pool` | none | map, `@vsn`, code_change | OK (tested) |
| `Polianka.BuildSlots.TestCache` | none | `State` struct (`table`), `@vsn 1`, code_change from the plain `%{}` | OK (named dets, not run; code_change tested) |
| `Polianka.Core.LinkListener` | none (acceptor is a spawned process) | map | OK (not run: TCP + named ETS) |
| `Polianka.Core.Indexes` | none | map of table names | OK (not run: named ETS) |
| `Polianka.Topic.Tables` | none | `State` struct (`meta`, `heir` monitor ref), `@vsn 3`, `code_change` (vsn 1 was `nil`, vsn 2 `%{heir: ref}`; owns the meta ETS and one ordered_set per topic, rows are plain maps) | OK (not run: named ETS, tested). The tables have an heir, `Polianka.Topic.Tables.Heir` (child before it; state `nil`, no funs, holds tables only): an owner crash hands them to the heir and the restarted owner takes them back, topic servers keep their rows (`Tables.watch/0` monitors the heir, `Tables.intact?/1` decides restore). Not in the tree on a hot-loaded node: `Tables.ensure/1` starts the heir and then it once with `Supervisor.start_child`; `code_change` names the heir on the existing tables |
| `Polianka.Topic.Tables.Heir` | none | `nil` | OK (no state; `init/1` is trivial) |
| `Polianka.ReadTiming` | none | map (file path, sample lists, ints) | OK (not run: telemetry handlers). Starts at the next restart (new app child) |
| `Polianka.Edge.Link` | none | map | OK (not run: TCP) |
| `Polianka.Edge.Runtime` | no process any more (step 10): a facade over `Edge.Node`; `handler/0` is `&handle/1` external. Note `handler(server)` for a non-default server returns a closure (tests only) | none | OK |
| `Polianka.Edge.Node` | none | supervisor `rest_for_one` named by the instance | OK. A change of this tree needs a node restart (it replaces the single Runtime process); `migrate_old_state/1` maps the old state onto the new processes (tested) |
| `Polianka.Edge.Node.Env` | `:o` holds config, root, db handle: atoms, MFA, binaries and a sqlite ref | map, `@vsn 1`, code_change | OK. Owns runtime.db, the mirror ETS and the full autonomy map; closes the db last on stop |
| `Polianka.Edge.Node.Tick` | none (instance name, a base `Runtime.State` with no funs, `ghost_swept`) | map, `@vsn 1`, code_change | OK. Linked ticker `Tick.Server`; sends `:root_watch` to every topic edge, runs the node-wide build and ghost probes in `Polianka.Tasks` |
| `Polianka.Edge.Node.Boot` | none (a transient task; no state) | task | OK. Prepares migrations and edges, then boots the topics 4 at a time |
| `Polianka.Edge.Runtime.JobsFeed` | passes `&HostDeps.emit/4` (external) to Jobs | map | OK |
| `Polianka.EdgeLink.Client` | `:command_handler` from `Runtime.handler()` = external capture; default handler fn is built per call, never stored | map, `@vsn`, code_change | OK |
| `Polianka.EdgeLink.Core` | none | map, `@vsn` | OK (not run: needs store) |
| `Polianka.Egress.Listener` | default `on_event` was `fn _ -> :ok end` (kept in cfg for the listener lifetime) | map | **fixed**: `&Listener.ignore_event/1` |
| `Polianka.EventStore` | none | map, `@vsn` | OK (owns core.db, not run) |
| `Polianka.TopicNode.CliSocket` | none (acceptor is a monitored Task.Supervisor child) | map, holds a `:stop` fun | OK (exception, tested by test/topic_node/cli_socket_test.exs). Only in a topic node tree (`POLIANKA_ROLE=topic`), loaded there by scripts/node-hot-load.sh; the `:stop` fun is `&System.stop/1` (external, survives a load) |
| `Polianka.TopicNode.Holders` | none | map (id, cli server name, timer ms, empty-check counter, flock port) | OK (exception, tested by test/topic_node/holders_test.exs and release_pin_test.exs). Only in a topic node tree, loaded there by scripts/node-hot-load.sh; `pin_release/3` adds the `:pins` key on first use, so the init shape is unchanged |
| `Polianka.TopicNode.Link` | `apply_fun`, `status_fun`, `append_fun` kept in the start options (captures of `Runtime.handle/2` and `Topic.append/2`, default none) | map | OK (exception, tested by test/topic_node/link_test.exs). Only in a topic node tree with `POLIANKA_HUB_URL` set, loaded there by scripts/node-hot-load.sh. `apply_fun`/`status_fun` are closures of `Polianka.TopicNode`: while they live, a second load of that module finds old code in use and is refused (that node is logged as needing a restart) |
| `Polianka.TopicLink.Hub` | none | map (store, connections, down, smokes) | OK (exception, tested by test/topic_link/hub_test.exs). The `{:fill, ...}` call adds no state (its fill runs in a `Polianka.Tasks` child). New process, started only with `topic_link_enabled` on (default off), so a hot load starts nothing |
| `Polianka.TopicLink.Transcribe` | none | empty map | OK (exception, tested by test/topic_link/replica_test.exs). Started lazily by `Transcribe.cast/3` under `Polianka.Core.Supervisor`, so a hot load needs no restart |
| `Polianka.EventStore.BlobMirror` | none | map, `@vsn` | OK (tested) |
| `Polianka.EventStore.ReadPool` / `.Worker` | none | map | OK (not run: sqlite readers) |
| `Polianka.EventStore.Watch` | none | map | OK (tested) |
| `Polianka.Config.Loader` | none (files + mtime stamps, plain data) | map | OK (tested) |
| `Polianka.ExportView` | default `:rows` was `&topic_rows/2` (local capture of a defp) | map, `@vsn` | **fixed**: `&ExportView.topic_rows/2` (tested) |
| `Polianka.GitLock` | none | map | OK |
| `Polianka.Machine.Pages.Readers` | none; named ETS `:polianka_machine_pages` (homed topics, nid -> topic cache, serves cache; never opens topic.db, asks the node over cli.sock) | map (`dir`, `every`, `hint_ms`, `seqs`) | OK (not run: needs a topic node socket) |
| `Polianka.Jcode.Conn` | none | map, vsn 2 | OK |
| `Polianka.Jcode.LaunchGate` | none | map: slots, running pids/monitors, queue of `{mon, from}` | OK (not run: named singleton, tested in `test/jcode/launch_gate_test.exs`) |
| `Polianka.Jobs` | defaults for `:emit` / `:now` were `fn` | map | **fixed**: `&Jobs.noop_emit/4`, `&Jobs.now_ms/0` (tested) |
| `Polianka.Persist.Latest.Index` | none | `State` struct (`files`: file to `{writer, owner}` pids), `@vsn 1`, code_change wraps the old bare map | OK (tested: `test/persist/latest_test.exs`, code_change in the upgrade tests) |
| `Polianka.Persist.Db` | `@vsn 1` | map `%{db, pending, timer, tables}` | OK (new module, no old state; `test/persist/db_test.exs`) |
| `Polianka.Keeper` | spec start is MFA | struct, code_change was identity | **fixed**: code_change rebuilds the struct (tested) |
| `Polianka.Root.DevRepo` | none | map | OK (tested) |
| `Polianka.Root.Server` | `:o` from `Edge.Runtime.ensure_root` is all MFA; `cb/2` accepts funs too | struct `State` vsn 2; v2 clause kept old keys | **fixed**: v2 clause rebuilds struct (tested) |
| `Polianka.Search` | none | map | OK (not run: search.db) |
| `Polianka.Records.Runner` | `:hint_filter` (test-only fault hook, `nil` in prod); reconciler `:state` is lane data and must hold no local funs | map; workers are short-lived `spawn_link` passes | OK (not run: needs a store and PubSub) |
| `Polianka.Records.Link` | none (link is a server name, store a name) | map of store, topic, link name, interval | OK (init checked in test/hot_load/state_shape_test.exs). Only on topic nodes with a hub url; idles under rollback and while every kind of the topic is `old` |
| `Polianka.Records.Requests.Reload.Runner` | none (a `Records.Runner` for kind `reload`; `:state` is the external `&Requests.runner_state/1`) | `Records.Runner` map | OK, **restart**. New hub child of `Records.Runners`: a hot load does not start it, and `HubRun` then runs a reload in the asking process as before (no runner, no hand advance needed: the started runner picks up open `reload` records at the next restart) |
| `Polianka.Session.Budget` | default `:now` was `&now/0` (local capture) | map, vsn 2 | **fixed**: `&Budget.now/0` (tested) |
| `Polianka.Session.Server` (gen_statem) | none in `Data` | struct, `@vsn 7`, code_change with `map_size` guard | OK (not owned; audited only). `pick_held` added without a bump: `Polianka.Records.PickHold` reads it with `Map.get` and writes it with `Map.put`, so a hot-loaded old `Data` without the key works. The v7 `code_change/4` clause fills it in, and `scripts/hot_load.exs` counts a gen_statem's `code_change/4` so the load is not refused |
| `Polianka.SlowLog` | telemetry handler `&__MODULE__.handle_event/4` (external) | map | OK |
| `Polianka.Health.Alive` | none | map (path, interval) | OK |
| `Polianka.Janitor` | none | list of options | OK |
| `Polianka.Drill` | none | map (o, task) | OK |
| `Polianka.Growth` | none | map (o, task) | OK |
| `Polianka.Compaction` | none | map (o, task) | OK (new child: `Supervisor.start_child` on hot deploy) |
| `Polianka.Store` | none | map | OK |
| `Polianka.Topic.Server` | none in state | map, code_change | OK (not run: topic registry) |
| `Polianka.Watches.Hub` / `.Watch` | cfg callbacks are external (`Polianka.Watches` defaults) | map, Hub `@vsn 3` (step 09c: wakes go through `Commands.Queue`; `code_change(2, ..)` batches the old `pending`/`retrying`/task wakes again via `Watches.Restore.moved/1`, drops `pending`, `retrying`, `tsup`, keeps queued wakes in `wakes`) | OK (tested: `test/upgrade/old_states_test.exs` Hub v2, `test/watches/hub_wake_restart_test.exs`). The old Supervisor's `Tasks` child stays until a node restart, unused |
| `Polianka.Commands.Queue` | queued items hold the `:send` closure of one attempt | map, `@vsn 2` (step 09c: `held` items, `released`, `done` answer memory; `code_change(1, ..)` adds the keys; tested in `test/upgrade/old_states_test.exs` Queue v1) | **exception**: entries live seconds; the queue is `:temporary` and `Topic.Server.resume_open` resubmits open commands if it dies. Child `QueueSup` needs a node restart or `Supervisor.start_child` |
| `Polianka.Watches.WakeRows` / Persist kind `:watch_wake` | none (rows are data: `cmd`, `owner`, `items`) | one `wake.<id>.json` row per open wake command under `<data_dir>/watches/<topic>` | OK. New kind is read by `Persist.kinds/0` on load; a row of an old hub does not exist (old wakes live in the Hub state, moved by `code_change`) |
| `Polianka.Edge.TopicSup` | none | supervisor, `rest_for_one`, `@vsn 1` | OK. `:temporary` under `Edge.Topics`; a restart of its child leaves sessions running |
| `Polianka.Edge.Tick.Server` | none (target pid, tick message, interval) | map `%{target, msg, ms}`, ticks are plain sends | OK. Linked to its owner (`Node.Tick`), dies and restarts with it |
| `Polianka.Edge.TopicEdge` | none in state (funs are call arguments, run in `Polianka.Tasks`); `Runtime.State` scoped to the topic holds pids, maps, refs and held inputs as data | map (`Runtime.State` + `:topic`, `:inst`), `@vsn 2`, code_change = `State.migrate` | OK. `:permanent` under its `TopicSup`; recovers from the session table and mirror on restart. v1 (bare serializer) to v2 needs a node restart (new tree) |
| `Polianka.Edge.SessionTable` | none | map `%{db, dirty, index?, ref}`, `@vsn 1` | OK. `:temporary`, linked to the runtime that starts it in `init` (one per runtime); owns a public ETS table named for the runtime pid. A hot load of the runtime (`code_change` before `@vsn 7`) starts it and hands it the old `sessions` map; only a node restart changes the supervision shape |
| `Polianka.Topic.Cell` | none | supervisor, `rest_for_one`, `@vsn 1`; replaces `Topic.Supervisor`. `:temporary` under `Polianka.Topics` | OK. Running old `Topic.Supervisor` cells keep working until their topic stops; the node restart makes every cell a `Topic.Cell` |
| `Polianka.Topic.Cell.Idle` | none (state: map topic/cell/last/idle_ms/gc) | map | OK. Read-only except the idle stop; only started with a new cell, so existing cells get it after the node restart |
| `Polianka.Topic.Writer` | none | map (topic, owners set, queue, nowait refs), `@vsn 1` | OK. `:permanent` child of `Topic.Cell` (before `Topic.Server`); cells started before the deploy lack it until the node restart (`Sink.Local` then gets `:no_writer`, but the direct path is only on after that restart) |
| `Polianka.Topic.Idle` | none | pure functions | OK |
| `Polianka.Health.Sampler` | none (state: opts keyword list and `%{name => since_ms}` map) | map | OK. Child added by `Supervisor.start_child` on hot deploy; read-only |
| `Polianka.Worktrees.Dirty` | none | map | OK |
| `Polianka.Worktrees.Snapshot` | none | struct `@vsn 1` (running reads and waiting `from` tuples; the read closure runs in a task and is not kept); owns the named ETS table `:polianka_worktree_snapshot` (rows are plain maps of trees, owners, merged `{branch, sha}` pairs and a monotonic time) | OK (not run: named ETS; tested in `test/worktrees/snapshot_test.exs`) |
| `Polianka.Worktrees.Prune` | none | `%{root: path \| nil, last: summary \| nil}`; sweeps run in `Polianka.Worktrees.Tasks`, never in the process | OK (tested in `test/worktrees/prune_test.exs`; state is a path) |
| `Polianka.Worktrees.ScopeMemory` | none (`put/3` and `recent/1` are external calls; the scope is a plain map) | `nil`; owns the named ETS table `:polianka_worktree_scope_memory` (rows `{sid, scope, at}`, monotonic ms). A hot reload starts it with `Supervisor.start_child` on first use, as Snapshot does | OK (not run: named ETS; tested in `test/tools/worktree_land_check_sandbox_test.exs`) |
| `Polianka.Worktrees.Repo` | queued serial jobs are closures in `:serial` | map | **exception**: entries live for one git op (seconds); a badfun needs two loads of `Repo` while a job is queued. Convert to MFA if `Repo` is hot-loaded often |
| `Polianka.Harness.Jcode.Acks` / `Polianka.Jcode.Ping` | none (pure functions over the Session.Server map; keys `:harness_branch`, `:harness_granted`, `:jcode_seq`, `:daemon_epoch` are added dynamically, `Process.send_after` timers carry plain tuples) | none of their own | OK. No `@vsn` bump: no struct field added; new keys are re-read on the next connect |
| `PoliankaWeb.Presence` | default `:ping` is `&ping/1` (local capture of a defp) | map | **glue**: `var/hlsafe-glue.diff` makes it `&__MODULE__.ping/1` |
| `PoliankaWeb.SessionLive.LiveText` | none | `State` struct (`watchers`, `subs`, `buf`, `timer`), `@vsn 1`, code_change from the plain map | OK (code_change tested) |
| `Polianka.Records.Monitors.Server` | none in production: `:stores` opt may be a 0-arity fun (tests only, default hub + open topic stores); named ETS `:polianka_records_monitors` and `:polianka_records_monitors_log` | plain map (`opts`, `keep`, `memo`, `history`, `slow`, `slow_at`) | OK (not run: named ETS tables and the monitors log file) |
| `Polianka.Records.Settings.TableOwner` | none (Agent state is the table name) | Agent child under `Polianka.Aux`, started on first use with a fixed id; owns `:polianka_records_settings_live` | OK, **restart**. Replaces the bare spawned owner. A hot load finds the table still owned by the old bare process and keeps using it; the supervised owner appears only after a node restart |
| `PoliankaWeb.PageCache` | none (`Task.start` closures run once); named ETS `@cache` | `State` struct (`vsn`, `dirty`), `@vsn 1`, code_change from the plain map | OK (not run: ETS table and PubSub; code_change tested) |
| `Polianka.Blobs.Derive.Warm` | none in production (`:run` is a test-only fun, nil otherwise); ffmpeg work runs in `Polianka.Tasks` children | plain map (queue, cursor, store, pace, busy task ref), no `@vsn`; restart rebuilds it and the backfill resumes from the newest blob | OK (documented exception; not run: the backfill starts 60 s after boot) |
| `PoliankaWeb.PageWarmer` | none in state; warm-up work runs in `Task.Supervisor` children | `State` struct (`ov_task` pid), `@vsn 1`, code_change from the plain map | OK (not run: starts warm-up on init; code_change tested) |
| `PoliankaWeb.TopicLive` (machine topic pages) | none | LiveView assign `:home` added; old sockets lack it, read with `assigns[:home]`. Node page verb gains op `{:topic, fun, args}` (`PoliankaWeb.Read.HomeTopic`); a node on the older release answers `{:node, _}`, so load the node before the machine. `machine_pages` now defaults on: a running machine agent starts the pages endpoint only after a restart; the page record scope becomes `"topic"` on the next fetch (the hub reads `"sessions"` as before) | OK, no process state shape change, no `@vsn` |
| `Polianka.TopicNode.Daemon` (a `Polianka.Machine.Daemon` under the topic node) | none (`:lease?`/`:start` funs live for one call) | as `Polianka.Machine.Daemon` below | OK, **restart**. New child of `TopicNode` (records lane A: the runtime's session starts go through it). A hot load leaves a running topic node without it and its launches keep the old retries (logged "no machine daemon runs here"); the guard appears after a node restart |
| `Polianka.Machine.Daemon` (machine agent and topic node guard) | `:watch` monitor ref per running session (rebuilt on the next start) | `@vsn 1`: entries gain `token`, `joinable`, `claimed`, `watch`; `code_change/3` fills vsn 0 entries, the old `{:reserve, sid, rel}` and `{:started, sid, ok?, why}` messages still answer | OK, **hot load**. Running sessions carried over have no watch, so the guard learns their exit from the next relaunch as before; new starts are watched. `Session.Server.DaemonGuard` (jcode relaunches) and the request join take effect at once. |

## Rules for new code

- Never store `fn` or `&local/n` in process state, opts kept in state, ETS or persistent_term.
  Use `&Mod.fun/n` (the function must be public) or `{m, f, a}`.
- Funs captured inside a short-lived Task or a single call are fine.
- When adding a struct field to process state, make `code_change/3` rebuild the struct and bump
  `@vsn`, and add the module to `test/hot_load/state_shape_test.exs`.
