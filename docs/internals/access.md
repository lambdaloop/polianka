# Access v2: bounds once per topic, one record, no expiry

> Access v2: the seven rules, bounds, the one access record, grants. Budget: 1400 tokens.

Design: access-redesign (revised), built by access-v2. The rule: granted access is the only rule,
no hidden exceptions; the fewest cards, and only irreversible things reach Lili.

## The seven rules and where they live

| Rule | What | Code |
|---|---|---|
| 1 Launch with the topic's bounds | Write sessions (build, ops, studio) start with every write grant of their topic: project roots, the topic folder, granted data dirs (no delete), their worktree and git metadata. Research and audit stay read-only plus scratch. Nothing inside the bounds is ever requested, so there is no card and no restart. | `Polianka.Access.Bounds` (`launch_access/6`), called from `Edge.Runtime.sandbox/4` |
| 2 One grants table, no expiry | Roots, broker/action/jobs grants and the manager delegation are rows of one topic table, allowed until revoked. Every card's default option is "allow for this topic". One Access panel per topic (topic settings, not per session) lists and revokes. | `Polianka.Access.Table`, `Broker.Glue.broker_grants/2`, `TopicSettingsLive` `#access` |
| 3 Bounds at topic start | The first Start card proposes the topic folder, repos, data dirs named in the task; approving it saves them as project roots. Later spawns are inside the bounds and card-less. | `Bounds.proposed/2`, `Tools.first_start_bounds/3`, `Edge.Runtime.save_first_bounds/3`, `ProjectRoots.suggestion/2` |
| 4 One readable record | `hub_access` returns the enforced record (writable, read-only overlays, masked, network, routes). The prompt line is rendered from the same record. `hub_access_request` judges against it: covered, granted, card raised, or "use this route" with the exact call. Paths are canonical (symlink spellings) and relative entries resolve against the session cwd. | `Access.view/1`, `Access.line/1`, `Access.routes/1`, `Access.Judge`, `Access.canon/2`, `Sandbox.bind_of/4` |
| 5 Secrets masked, jobs a route | Credentials stay masked. Cluster jobs go through the broker. A jobs grant is `host: program ...` (`login2: bsub bjobs bkill bpeek`) or `*` and runs at once with no card. `hub_watch` job checks run hub-side. The broker mounts the real /dev, so GPUs work. | `Broker.jobs_match?/3`, `Glue.jobs_grants/3`, `Watches.Core`, `Watches.Watch`, `Access.job_patterns/1` |
| 6 Launch self-test | At launch the hub probes each writable path, /dev/shm, /proc/self, tmp and a git commit in the worktree. A failure is a hub bug reported to the manager, never to the session as "ask for access". | `Polianka.Sandbox.SelfTest`, `Jcode.Daemon.launch/1` |
| 7 Manager asks for topic access up front | `hub_request_topic_access {add, why}` (manager only; paths, network, jobs, commit, job hosts) raises ONE card. Lili's Allow records one revocable `access` grant on the topic: the manager's allowance, not a session grant. Nothing launches or runs with it by itself: a session's access request routes to the manager (`hub_access_request`, `hub_approve` allow) when the topic's approval mode lets the manager decide access (`manager_all` and `manager_routine` do, `human_all` does not), and a job inside the topic's job grants routes to the manager (`hub_approve` once). A broad write (`/`, `*`, `~`) and publish, upload and data_delete stay one card to Lili. | `Tools` `hub_request_topic_access`, `Tools.check_topic/3`, `Edge.Runtime.topic_grant_answered/5`, `Polianka.TopicAccess`, `Glue.topic_access_grants/2` |

## Sandbox facts behind the GPU and multiprocessing fix

- Landlock denied writes to `/proc/self`, so CUDA could not name its threads (error 304). `polianka-exec`
  now has a `P_PROC` profile (read, write file, truncate, ioctl) for `/proc`.
- `/dev/shm` is a private tmpfs per session with full rights, so `multiprocessing` semaphores work.
- `hub_run_approved` ran with an empty /dev; it now binds the real /dev (GPUs visible).
- `priv/bin/polianka-exec` is built by `make -C native/polianka_exec` (scripts/deploy.sh runs it).

## The standard writable set

One config key, `sandbox_extra_rw` (`docs/config.md`, code `Polianka.Sandbox.Standard`), lists what every sandboxed
session may write beyond its own grants: only the download cache subfolders `~/.cargo/registry`, `~/.cargo/git`,
`~/.cache/uv`, `~/.cache/pip`, `~/.cache/huggingface/hub` and `~/.cache/rattler` (the pixi package cache). Tool homes
stay read-only: `~/.cargo` itself (so `~/.cargo/bin` and `~/.cargo/config*`), `~/.rustup`, `~/.pixi`,
`~/.local/share/uv` and the rest of `~/.cache`, because Lili runs those binaries and hooks outside the sandbox. `~` is
the session's user home, a dir that does not exist is skipped, a set value replaces the list and `[]` turns it off.
Credential and tool config files (`~/.cargo/credentials*`, `~/.cargo/config*`, the Hugging Face `token` and
`stored_tokens`) are read-only overlays whether or not they exist, so a set value that covers their dir cannot create
them (an absent one gets an empty placeholder first).

Known gap: the cache subfolders are shared by all sessions and read-only sessions can write them too. uv and pixi
hardlink from them into venvs and envs Lili runs, and an extracted crate under `registry/src` is not re-verified, so a
session could alter code that runs unsandboxed. Per-session cache homes are the stronger fix (follow-up).

Never writable: `~/.ssh`, `~/.gnupg`, `~/.config/gh`, `~/.netrc`, `~/.git-credentials`, `~/.jcode`
(the session writes its own jcode home, a private dir under its run dir, where its `mcp.json` is seeded), and the
home itself.

## Masks, hub data and writes (no hard floor)

There is no hard floor. Nothing under the hub data dir (`/nvme1/karashchukl/polianka-data`) is refused: reads go
through a read-only helper, and writes go through the normal approval path with a backup first.

Masks are the paths a sandboxed host command cannot read: a run binds `/dev/null` over each one that exists
(`Polianka.Broker.Masks`, bound by `Polianka.Broker.Confine.bwrap_argv/2`). Each mask stays because it gives control of
the hub itself:

| Mask | Why it stays hidden |
|---|---|
| `$RELEASE_ROOT/releases/COOKIE` | the hub node's cookie: whoever holds it can join the hub's BEAM node and run code in it |
| `~/.erlang.cookie`, and each group home's `.erlang.cookie` | a user's BEAM cookie: the same control over that user's nodes |
| `<data_dir>/node.env` | the node env file: node secrets and settings |
| `$XDG_RUNTIME_DIR/jcode*.sock` | control sockets of running jcode daemons |

Credentials (`~/.ssh`, `~/.gnupg`, `~/.config/gh`, `~/.netrc`, `~/.git-credentials`) are the separate credential masks
in `Polianka.Sandbox.CredMasks`, unchanged here.

- Lift: a manager's `once_lift` answer on a broker card (`hub_approve`, option `once_lift`) drops the masks for that one
  run only (`lift_masks` on the run record). `once` and `topic24` never lift them.
- Extra masks: config `:access_masks` adds paths (`docs/config.md`). It cannot remove a built-in mask.
- Writes to a hub database: a host command that names a `*.db` under the hub data dir or the live data dir is a normal
  approval (a card, or a topic grant). Before it runs, `Polianka.Broker.Safeguard` copies each touched db with
  `VACUUM INTO <data_dir>/backups/pre-write/<UTC timestamp>-<name>`. The copy refuses to overwrite an existing file and
  is bounded at 900 s; if the copy fails the run does not start ("not run"). The copies are listed on the run record as
  `db_backups` (`db`, `copy`, `bytes`). The audit row is the `broker.ran` event: who approved, the argv, the cwd and the
  paths.
- Reads of a hub database: `priv/scripts/hub_db_read.py [--snapshot] <db> <sql>`. The statement must start with `SELECT`,
  `WITH`, `VALUES` or `PRAGMA`, and the authorizer allows only `SELECT` and read-only `PRAGMA`. Anything else exits with
  status 2 and is not run.
- The helper first opens the file read-only. On core.db that failed with "database is locked" (12-09), so it reads a copy:
  the db is copied, then its `-wal` (the WAL header salt is checked, and the copy is retried if the hub reset its WAL in
  between). The copy holds no lock on the hub's file. The output's `source` says `live` or `snapshot`. A snapshot of
  core.db (3.6 GB) took about 8 s and needs that much free space in the temp dir plus 1 GiB. A snapshot shows the state at
  the time the WAL was copied, not a locked point in time.
- Repairs: reviewed one-off repair scripts live in `priv/scripts/db_repairs/`. Run one through `hub_run_approved` with
  the target db and a new backup path as argv; the backup and audit steps above apply.

Private per session: `TMPDIR`, the caches under it, and `XDG_RUNTIME_DIR` (`<run>/tmp/xdg-runtime`, mode 0700; the
host's `/run/user` stays unseen). `~/.erlang.cookie` shows the session's own random cookie (`<run>/erlang.cookie`,
0400) so `erl` and `mix` can run distributed inside the sandbox, and the hub's cookie stays masked.

Loopback needs no grant: the default sandbox shares the host network, and under egress (`--unshare-net`) bwrap brings
`lo` up and `NO_PROXY` exempts `localhost,127.0.0.1,::1`. Landlock only denies the hub's own ports (4369-4379).

With `commit` on, the session's whole git dir is writable (the main `.git`, or a linked tree's admin dir plus the
common dir), so refs, `packed-refs`, reflogs and `*.lock` files work. `hooks` and `config` stay read-only overlays.

## What still reaches Lili

New topic bounds (one card at the first Start), topic-wide grant cards and project-root proposals (one card each,
the manager cannot approve its own topic-wide grant), broad writes (`/`, `*`, `~`) from any session, deleting or
overwriting data the session did not create, publish / push / upload / deploys, and outside-sandbox commands with no
matching grant. Session access requests (other than broad writes) and build spec cards go to the topic manager, which
answers with `hub_approve`; they reach Lili only as a muted line in her inbox. An unanswered cluster-jobs card goes
ahead after 10 minutes.

## Migration

Nothing is rewritten: old grants keep working. Expiry is ignored when reading grants (an expired
24 h grant is in force again, so no approval Lili gave is lost), legacy "topic24" answers are accepted,
and old project roots, delegations and access records are the rows of the table.

## Cases that need no card but were in the 24 h table

- 19: `var/tmp` is not writable. Use `$TMPDIR` (private /tmp per session); shared /tmp is not a write target.
- 20: `cp -p` fails because Landlock does not grant chown/utime on files copied from outside. Use `cp` without `-p` (or `cp --preserve=mode`).
- 24: deleting an empty directory the session created: Landlock `--nodelete` returns EACCES inside the sandbox
  and nothing is raised as a card (the old guard card is gone).
- 12: a periodic audit with no suspect sessions saves its guard patch and logs; it no longer raises a card.
- 10, 15, 17 (duplicate Start cards) and 22, 23 (not access) are out of scope here.
