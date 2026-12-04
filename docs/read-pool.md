# Event store read pool and snapshots

> Event store read pool and snapshots: why and how core.db reads avoid the writer. Budget: 1300 tokens.

## Problem

core.db was opened with `locking_mode=EXCLUSIVE` + WAL. On NFS that was the only
safe WAL setup: WAL normally keeps its index in a mmapped `-shm` file, and shared
memory over NFS is not coherent (spec §6.3). Exclusive mode keeps the index in heap
memory, but then no second connection can open the file, so every read ran on the
writer's single connection and a heavy read delayed every append behind it.

## Options considered

1. **NORMAL locking + WAL + reader connections with the default `unix` VFS.**
   Rejected: the wal-index then lives in `core.db-shm`, mmapped on NFS. Coherence of
   mmapped pages across clients (and even the POSIX locks guarding them) is not
   guaranteed on NFS; corruption risk. It would also let outside processes open the
   database again, which the ledger policy forbids (an outside reader can block the
   writer's checkpoint and wedge the hub).
2. **A dedicated reader process in the same VM with its own EXCLUSIVE connection.**
   Impossible: EXCLUSIVE excludes all other connections, in-process ones included.
3. **The `unix-excl` VFS + NORMAL locking + WAL + an in-process pool (chosen).**
   `unix-excl` is SQLite's built-in variant for exactly this case: it takes the
   POSIX lock on the database file exclusively for the whole OS process, and keeps
   the wal-index in heap memory shared by all connections to that file inside the
   process (one `unixShmNode` per inode, no `-shm` file is ever created). So:
   * no shared memory on NFS, the same as before;
   * other OS processes (an outside `sqlite3`, a second hub) still get
     `database is locked`, the same as EXCLUSIVE mode, and the lease file remains
     the multi-host guard;
   * connections inside the BEAM see each other's WAL commits through the heap
     index, so readers get committed snapshots and the writer commits while readers
     hold read transactions (normal WAL semantics).

   Verified on the NFS4 mount (prototypes, and `read_pool_test.exs`): no `-shm`
   file, `/proc/locks` shows one exclusive POSIX lock held by the BEAM, external
   Python sqlite3 is refused, a reader sees new commits, a writer commits during a
   long read.

## Design (`Polianka.EventStore.ReadPool`)

* The writer opens `file:<path>?vfs=unix-excl` in NORMAL locking, takes the lease,
  then starts the pool (option `read_pool: n`, default 4; 0 disables it and reads
  run on the writer as before). Readers only open after the writer holds the lock
  and lease.
* The pool is linked to the writer: when the writer stops it shuts the pool down
  before closing its own connection, so no stray reader keeps the process lock
  (which would block a takeover). A crashed pool is restarted by the writer.
* Workers each own one connection with `PRAGMA query_only=1` (opened read-write
  because `SQLITE_OPEN_READONLY` on unix-excl downgrades the process lock).
* `Reader.q/4` (and so `read`, `stream`, `entities`, every Reader function) calls
  `EventStore.pool_read/4`: manager -> free worker, or a bounded queue
  (2 000, then `{:error, :overloaded}`). Requests whose caller deadline passed
  while queued are answered `{:error, :timeout}` without running.
* Per-read deadline: the worker runs `EventStore.bounded_read/5` with the caller's
  deadline (cap 15 s); past it `sqlite3_interrupt` stops the query on that worker's
  connection only.
* A killed worker answers its in-flight caller `{:error, {:reader_down, _}}` and is
  restarted (backoff 100 ms .. 5 s). The writer is unaffected.
* `EventStore.Watch` probes the writer directly (`{:q, "SELECT 1"}`), since reads
  no longer tell anything about writer health.
* Writes through `Reader.q` are rejected (`attempt to write a readonly database`);
  ad-hoc writes must go through `EventStore.call(store, {:q, sql, params}, t)`.

Same VM caveat: a second `EventStore` on the same file inside one BEAM now gets the
SQLite lock (it is per process); the lease and the `:global` owner check refuse it
("store leased by ..."), as tested in robustness_test.exs.

## Snapshots

Never open a live core.db from outside the node. Use:

    scripts/db-snapshot.sh [DEST]                       # via bin/polianka rpc
    mix polianka.snapshot DEST [--node N] [--cookie-file F]   # via :erpc

Both call `EventStore.snapshot/3` inside the node: `VACUUM INTO tmp` on a separate
unix-excl connection, fsync, `quick_check` + event count on the copy, atomic rename
to DEST, fsync of the directory. One snapshot at a time; DEST must not exist.

`VACUUM INTO` runs inside one read transaction, so the copy is consistent, and in
WAL a reader never blocks the writer: appends keep committing during the copy
(measured below), no paging needed. Cost: checkpoints cannot pass the snapshot's
read mark, so the WAL grows for the duration of the copy and is checkpointed after.

## Readers outside the store

The store opens `topic.db` with the `unix-excl` VFS and needs an exclusive
lock. Any other process with the file open holds a POSIX read lock and the
node cannot start (universal-fish, 12-04: an agent ipython kernel kept a
`mode=ro` connection for 14 hours). Rules:

- Outside readers (scripts, export, verify, inventory, agent kernels) open
  read-only and close in the same function: `after`/`Sqlite3.close` in
  Elixir, `contextlib.closing(...)` or `try/finally` in Python.
  `test/lint/readonly_opens_test.exs` checks lib/ and scripts/.
- For a quick look at a live file prefer `?mode=ro&immutable=1` (no lock
  taken, ignores the WAL) or a copy.
- When the node still finds the file locked it reads `/proc/locks`
  (`Polianka.EventStore.LockHolders`) and names the holder (pid, command,
  age, parent) in node.log and in the `bin/polianka-node` error. It stops a
  stray of ours (agent kernel, sqlite3 shell, a `scripts/*.py`, same uid)
  with SIGTERM unless `store_stop_strays` is off. It never stops a live
  jcode or someone else's process: it gives up at once and says who to stop.
  Another polianka node is waited for as before.
- Migration preflight blocks on a `topic.db` held by anything other than
  its own node, and the window names any holder left after thaw.

## Measurements

See test output of `test/event_store/read_pool_test.exs` (numbers in the lane report).
