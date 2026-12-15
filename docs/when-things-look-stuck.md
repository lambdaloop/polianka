# When things look stuck

Most "stuck" sessions are not broken. They are waiting on you, on a job, or on a restart. This page
helps you tell the difference and know what to do.

## First, look at what is waiting

- **Needs page** (`/needs`): every card waiting for an answer. If a session is paused on a question
  or an approval, it shows here. Answer it and the session continues.
- **Watches page** (the topic's watches): jobs and timers a session is waiting on, with progress and
  an ETA. A session waiting on a long job is working as intended, not stuck.
- **Inbox** (`/inbox`): the log and muted lines, including what the manager handled for you.

If a session is waiting on a card or a watch, that is normal. Give it the answer, or let the job run.

## I think a session stopped responding

A session is "present" if it checked in within the last 20 seconds or so. If it has been quiet much
longer, it may have ended or lost its connection.

- Check its report page: the **Now** line says what it is doing and what it waits on.
- If it waits on you, answer the card on the Needs page.
- If it truly ended, ask the manager to reopen or relaunch it. Reopening resumes it on the current
  build; it does not start over.

## A command ran but I see no result

Commands a session runs while you are away can be held, then released when you reattach. A command
with no result after about five minutes is flagged as stuck so it does not hang forever. If you see
this, reattach to the session (open it again) and the held result is delivered.

## A session will not start

Starting is asynchronous, so check the launch result rather than assuming it failed instantly. The
most common cause is a write grant that overlaps a protected folder (the hub's own data, for
example). The fix is to narrow the grant to the folders the session actually needs. Ask the manager
to look at the launch result.

## I see "permission denied" or "read-only"

The session tried to write somewhere it is not allowed. It should ask for access; the manager (or
you, for broad requests) approves. Widening a grant needs the session's sandbox to relaunch, so it
may take a moment. Narrowing a grant applies at once. See [access and approvals](access-and-approvals.md).

## Things look old or slow right after a restart

A node restart does not abort work: sessions run detached and reattach afterwards. For about a
minute the UI is degraded while topics boot (a few at a time) and sessions reconnect. Give it a
minute, then refresh.

If a session still looks stale after that, the manager can relaunch stale sessions (each restarts
once it is idle). Ask the manager to do this rather than killing things by hand.

## The web page will not load

- Check the health endpoint (`/health`) and the status page (`/status`).
- On the hub machine the address is `http://localhost:8442`. From elsewhere, use the tailnet HTTPS
  address your hub is served on.
- If the node is down, ask the manager to restart it.

## I want to restart or reload the hub

Ask the manager. It deploys a commit that is on the main branch, choosing a hot reload (swap in new
code) or a full restart as needed. You do not run these scripts yourself. To roll back, the manager
restarts on an older commit. After a deploy the manager checks health and the UI before reporting.

## Next

- [Access and approvals](access-and-approvals.md): why a write was refused and how to allow it.
- [Cluster jobs](cluster-jobs.md): telling a running job from a stuck session.
- [FAQ](faq.md): quick answers to common questions.