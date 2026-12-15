# The manager

Every topic starts with one session called the **manager**. It is the agent you talk to. It runs the
topic: it plans the work, starts helper sessions, keeps the record, and brings you the decisions
only you can make. You do not manage the helpers yourself.

## What it does for you

- **Plans and splits the work.** For a big job it writes a short plan and starts helper sessions,
  one per piece, then checks their work.
- **Starts and stops helpers.** It can start a builder to change code, a worker to run a task, an
  operator to tend jobs, a reviewer to check results, and so on. It retires them when they are done.
- **Answers routine requests itself.** When a helper needs a little more access or proposes a small
  build, the manager usually decides on its own. You see a muted line in your inbox, not a card.
- **Keeps the record.** It writes down durable facts and agreements (the ledger) so every session in
  the topic shares them.
- **Brings you the real decisions.** Anything irreversible, anything broad, and the topic's starting
  bounds come to you as a card. See [Questions and answers](questions-and-answers.md).

## What it decides alone, and what it brings to you

**Alone (you see a muted line):** routine access requests from its sessions, small build plans, and
jobs that fall inside the topic's existing grants.

**Brings to you (a card):** the topic's starting access bounds, deleting or overwriting data,
publishing, pushing, uploading, deploying, very broad writes, and anything outside the sandbox with
no matching grant. The manager cannot approve its own topic-wide grant; that one is always yours.

## How to talk to it

Type plain words in the TUI. Some things you can ask:

```
Summarize what every session is doing right now.
Start a builder to fix the failing test in parser.py.
The change is landed and tested. Deploy it.
What is waiting for me?
```

The manager is an agent too, so it follows the same access rules as every other session. It cannot
quietly give itself more power.

## The helpers it can start

Each helper has a role, and each role gets its own tools:

- **builder** changes code in its own worktree, tests it, and lands it.
- **worker** runs a focused task.
- **operator** tends long-running jobs and services.
- **reviewer** checks work independently.
- **studio** does design and figure work.
- **research / thread** reads and summarizes without changing code.

You will see these as sessions on the topic's pages. You can open any of them, but you normally talk
to the manager and let it coordinate.

## Next

- [Questions and answers](questions-and-answers.md): the cards it sends you.
- [Access and approvals](access-and-approvals.md): what it and its helpers may do on their own.
- [Claims and reports](claims-and-reports.md): where the work shows up.