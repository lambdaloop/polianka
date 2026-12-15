# Approvals without the guard

> What waits for Lili's tap now that the tool-call guard is gone, and what stays quiet. Budget: 1100 tokens.

The tool-call guard is gone (Lili, 05:37). The kernel enforces access, and the
irreversible actions still wait for Lili's tap.

## Quiet by default (Lili, 05:43: "it shouldn't constantly ask me")

Cards are only for the truly irreversible, and each card can be remembered:

- Code, worktrees, scratch, the session's tmp and home: full read/write/delete,
  never a card. Commits are local and undoable, so no card.
- Data paths: create and append freely; only deleting or overwriting an
  existing file needs a card.
- Network-on sessions keep the full network (as today). git push is gated by
  credentials, not by network: ~/.ssh keys, gh tokens and git credential
  helpers are masked inside the sandbox, so clone/fetch work and a push fails
  with "no credentials" until the broker runs it. No proxy prompts.
- Network-off sessions get model hosts plus common read-only hosts (package
  registries, GitHub/GitLab fetch, docs sites) without a card.
- Every card offers "once" and "for this topic" (a standing grant, kept until
  revoked: no 24 h expiry; see docs/access.md). A standing grant covers later matching requests silently, so a
  session that pushes ten times asks once.
- Build spec cards and session access requests (not broad writes) go to the topic manager under the topic's
  approval mode (`manager_all` is the default): it answers with `hub_approve`, and Lili sees a muted line, not a card.
- Denials never page Lili by themselves: the agent gets a clear error and
  decides whether the action is needed; repeated identical asks within a grant
  window are merged into one card, and so are identical pending requests (same session, class, argv, cwd and paths,
  or the same access or settings request).
- A card for the manager never answers itself and never moves to Lili. The manager is reminded after
  `approval_remind_first_s` (5 min) and every `approval_remind_every_s` (15 min) until it answers, the asking
  session shows "waiting on manager", and after `approval_session_note_s` (15 min) the session gets a "still waiting"
  message. An answer whose grant was not applied (host failure, or nothing taken within `access_apply_wake_s`)
  wakes the session and the manager with the remedy `hub_access_request` with `repair: true`.

## What the sandbox denies by default

| Action | Enforced by | Default |
|---|---|---|
| Delete or overwrite data (rm, truncate, rename over a file) in data paths | Landlock `--nodelete` | denied |
| Write outside the session's writable paths | bwrap binds + Landlock | denied |
| Network for sessions without network access | bwrap `--unshare-net` + egress proxy allowlist (model hosts only) | denied |
| Upload / publish to a host (HTTPS) | egress proxy | denied unless allowed or granted |
| git push (ssh or https) | credentials masked (~/.ssh, gh/git tokens); fetch still works | denied |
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
