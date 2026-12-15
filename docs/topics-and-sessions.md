# Topics and sessions

A **topic** is one piece of work, tied to the folder you opened it from. A **session** is one agent
run inside that topic. Every topic has a manager session; the manager can start more sessions to
help. This page covers opening, closing, and where things live.

## I want to start work in a folder

```bash
cd ~/projects/my-analysis
pjcode                 # picker, or type a new name
pjcode my-analysis     # open or create this topic directly
```

A new name creates the topic. An existing name resumes it. Names are lowercase words joined by
dashes, up to 40 characters; the default is the folder's name.

To open a topic without the text interface (for scripts or a quick check):

```bash
pjcode my-analysis --headless
```

## I want to see what topics this folder has

```bash
pjcode topics --json
```

This lists the folder's topics as JSON (name, status, last update). The picker you get from a bare
`pjcode` shows the same list in a friendlier form.

## I want to run several pieces of work at once

Open a different topic from each folder (or give each a different name). Topics are independent:
each runs in its own processes, so a slow or busy topic does not hold up another. You can have many
open at the same time and check them all in the web hub.

One rule: you cannot open a new topic from inside a manager you are already in. Exit that manager
first, then run `pjcode` again.

## I want to stop for the day

```bash
pjcode close my-analysis
```

`close` (also spelled `leave`) stops every session of the topic and ends its processes. Quitting the
TUI does the same thing, once no other terminal still has that topic open. The hub treats a terminal
as gone if it has not checked in for about 20 seconds.

Closing is not deleting. The record, the files, and the findings stay.

## I want to pick up where I left off

```bash
pjcode my-analysis
```

The sessions resume on the current jcode build. If the hub was restarted or updated while you were
away, your sessions reattach automatically and you see what happened in the meantime.

## Where things live

You rarely need these paths, but they help when you go looking:

- **Build worktrees.** A session that changes code works in its own git worktree under
  `dev/worktrees/<name>` in the repo, on its own branch. It never edits the shared checkout directly.
- **Session scratch.** Each session has a folder `dev/sessions/<name>/` for its notes, outputs, and
  report.
- **The hub's record.** Live data (the event store and topic registry) is on the hub machine's local
  disk under `/nvme1/<user>/polianka-data`. This is the hub's own storage; you read it through the web
  pages, not by opening the database file.

## What a session actually is

Under the hood, a session is a jcode process running on the machine that hosts it (the "edge"
machine). It is detached from the hub, so it keeps running across a hub restart. The hub keeps the
record and the pages; the edge machine runs the agents. You do not manage these processes yourself:
`pjcode` and the manager do it for you.

## Next

- [The manager](the-manager.md): what it does and what to ask it.
- [Access and approvals](access-and-approvals.md): what a session may do on its own.
- Engineering detail on topic placement: [topic-node](internals/topic-node.md).