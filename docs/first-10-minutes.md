# Your first 10 minutes

This walks you from nothing to a running topic you can watch and talk to. You need a machine where
`pjcode` is installed and the hub is running. If you are not sure, ask whoever set up your hub.

In the repo the command is `bin/pjcode`; once it is on your PATH you can just type `pjcode`.

## 1. Open a topic from your folder

Go to the folder you want to work in, then run:

```bash
cd ~/projects/my-analysis
pjcode
```

With no name, `pjcode` shows a picker: the topics already opened from this folder, or a place to
type a new name. Pick one, or type a name like `my-analysis` and press Enter. A new name creates a
new topic.

You can skip the picker by naming it directly:

```bash
pjcode my-analysis
```

Topic names are lowercase words joined by dashes, up to 40 characters. If you do not type a name,
the folder's name is the default.

## 2. Say what you want

You are now in jcode's text interface (the TUI), talking to the topic's **manager**. Type a request
in plain words and press Enter, for example:

```
Look at the CSVs in data/ and tell me which columns have missing values.
```

The manager reads your folder, runs what it needs, and replies. For bigger jobs it starts helper
sessions and coordinates them. You keep talking to the manager.

## 3. Watch it in the web hub

Open the hub in a browser. On the hub machine the address is `http://localhost:8442`; from your
laptop or phone use the hub's tailnet HTTPS address (the one your setup uses). Sign in if it asks.

- The **home page** lists sessions. Click yours to see its report, what it is doing now, and what it
  found.
- **Needs** (`/needs`) holds the questions and quick approvals waiting for you.
- **Activity** (`/activity`) shows where time went, by day.

The phone view is the same pages, narrower. You can answer a question from your phone.

## 4. Answer its first question

When the manager needs a decision only you can make, it sends a **card** with options and a
recommendation. You will see it in the TUI and under Needs in the web hub. Tap an option (or type
your answer). If you do nothing, a reversible question goes ahead with its recommendation after
about 10 minutes, so work does not stall while you are away. See
[Questions and answers](questions-and-answers.md).

## 5. Close when you are done

```bash
pjcode close my-analysis
```

This stops the topic's sessions. Quitting the TUI also closes the topic once no other terminal has
it open. Nothing is lost: opening the topic again resumes it.

```bash
pjcode my-analysis        # back where you left off
```

## If something looks off

- A session seems quiet: it may be thinking, running a job, or waiting for you. See
  [When things look stuck](when-things-look-stuck.md).
- A command asks for approval: that is normal for anything outside the session's own space. See
  [Access and approvals](access-and-approvals.md).

## Next

[Topics and sessions](topics-and-sessions.md) explains opening, closing, and where files live.