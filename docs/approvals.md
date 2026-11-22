# Approvals without the guard

The tool-call guard is gone (Lili, 05:37). The kernel enforces access, and the
irreversible actions still wait for Lili's tap.

## What the sandbox denies by default

| Action | Enforced by | Default |
|---|---|---|
| Delete or overwrite data (rm, truncate, rename over a file) in data paths | Landlock `--nodelete` | denied |
| Write outside the session's writable paths | bwrap binds + Landlock | denied |
| Network for sessions without network access | bwrap `--unshare-net` + egress proxy allowlist (model hosts only) | denied |
| Upload / publish to a host (HTTPS) | egress proxy | denied unless allowed or granted |
| git push (ssh or https) | no ssh (port 22 blocked), no forge host on the proxy | denied |
| Job submission (bsub, sbatch) | LSF/Slurm bin dirs `--noexec` | denied |

Landlock rules can only be tightened in a running process, never loosened, so an
approval can't widen the session's own sandbox. Approved actions run in one of
two ways:

## 1. One-shot network hole (upload, publish over HTTPS)

1. The proxy refuses the CONNECT, logs a deny event (session, host, port, time)
   and answers 403 with: "<host> is not allowed for this session; ask with
   hub_access_request {upload:{hosts:[...]}}".
2. The agent asks. Lili gets the usual tap-to-approve card.
3. On Allow, the edge calls `Polianka.Egress.grant(session, host, ttl 10 min,
   max_conns 1)`. The agent re-runs the same command. The hole closes after that
   connection or after the TTL.
4. Standing grants (e.g. L-7JGF-0022 publish, or a granted upload host) are
   passed to the proxy as allow patterns while they are valid: no card.

## 2. Broker for push and data deletes

1. The agent calls `hub_run_approved {cmd, cwd, class: publish|data_delete,
   paths}`. Polianka shows the exact command and paths on a card
   (irreversible_class). Nothing runs before the tap.
2. On Allow (or a matching standing grant), the edge runs that exact argv once,
   outside the session sandbox: its own bwrap with network, the session's
   credentials (ssh agent / gh token from the host, never visible inside the
   session), write and delete rights limited to the listed paths, a 10 min
   timeout and an output cap.
3. The output comes back to the session as a tool result or wake. The command,
   approver, exit code and output digest go to the event log (idempotency key =
   the ask id, so a retry never runs it twice).

## Before it goes live

- Lili sees this page and the before/after table (what used to be a guard card
  and what it is now) in a hub post.
- e2e: rm in a data path fails, `git push` fails, then the same push via the
  broker after an approved card succeeds once; an upload to an unlisted host gets
  a 403, then a grant allows exactly one connection.
- The TS guard stays live until the topic moves to Elixir hosts.
