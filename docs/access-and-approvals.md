# Access and approvals

Each session runs in a **sandbox**: a fenced area where it can read almost anything but write only
in the places it is allowed. Most of what it does is quiet and needs nothing from you. A few things
need your tap, and a few never happen without it. This page explains which is which, in plain words.

The goal is simple: you should not be asked constantly. Cards are for the things that matter.

## What runs quietly (no card)

- Reading files, and writing or deleting in its own spaces: the code it is allowed to change, its
  worktree, its scratch folder, its private temp folder, and its home.
- **Local git commits.** They are undoable, so they never ask.
- **Creating or appending** to data files. Making a new file is free.
- Talking to the model, and fetching packages and source code (see network below).
- Talking to services on its own machine (localhost).

## What needs your tap

- **Deleting or overwriting an existing data file.** Making a new file is free; removing or
  replacing one you already had needs approval. A backup is taken first.
- **Publishing, pushing, uploading, deploying.** Anything that leaves the machine or changes what
  others see.
- **Very broad writes** (the whole disk, your whole home, a wildcard).
- **Running a command outside the sandbox** that has no matching grant.
- **Submitting a cluster job**, unless the topic already has a job grant. See
  [Cluster jobs](cluster-jobs.md).

Many of these are handled by the **manager** first. Routine access requests and small build plans go
to the manager, which decides and shows you a muted line, not a card. The ones above that are
irreversible or topic-wide always come to you.

## What never runs without you

Deleting data, publishing, and uploading are **irreversible**. They wait for your approval with no
timeout. Nothing runs before you tap. See [Questions and answers](questions-and-answers.md).

## Your credentials stay hidden

Inside the sandbox, your secrets are masked: SSH keys, GPG keys, GitHub tokens, git credential
files, and the jcode home. A session cannot read them.

This means `git clone` and `git fetch` work (they need no secret), but `git push` fails inside the
sandbox with "no credentials". To push, the session asks; after you approve, the hub runs the push
for it using your credentials, which never become visible to the session. The same path handles
uploads and deletes.

## Network

- A session with **network on** has the full network.
- A session with **network off** (the usual case for research) can still reach the model hosts and
  common read-only hosts: package registries, GitHub/GitLab fetch, docs sites. No card for those.
- Any other host needs a grant. The session asks, you approve a host, and it can reach it.

GPUs and Python multiprocessing work inside the sandbox: the real devices are visible and each
session gets its own shared-memory space.

## "Once" or "for this topic", and the Access panel

Every approval card offers **once** (just this action) or **for this topic** (a standing grant that
covers later matching actions silently). Standing grants do not expire.

Each topic has one **Access panel** in its settings. It lists every grant the topic holds and lets
you revoke any of them. Revoking takes effect right away.

## I want to see what a session is allowed to do

Open the topic's Access panel, or ask the session "what access do you have?" It can show its own
enforced record: what it can write, what is read-only, what is masked, and its network rules.

## I want to let a session push, or reach a new host

Let it try. It will raise a card naming the exact command or host. Approve **once** or **for this
topic**. If you want it to stop asking for a recurring action, choose "for this topic".

## I want to take access away

Open the topic's Access panel and revoke the grant. The next matching action asks again.

## Next

- [Questions and answers](questions-and-answers.md): how to read and answer the cards.
- [Cluster jobs](cluster-jobs.md): the job grant and submitting work.
- Engineering detail: [access](internals/access.md), [approvals](internals/approvals.md), [egress](internals/egress.md).