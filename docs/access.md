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

Never writable: `~/.ssh`, `~/.gnupg`, `~/.config/gh`, `~/.netrc`, `~/.git-credentials`, the hub data dir, `~/.jcode`
(the session writes its own jcode home, a private dir under its run dir, where its `mcp.json` is seeded), and the
home itself.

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
