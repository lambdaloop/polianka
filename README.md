# polianka-elixir

Polianka is a hub for AI coding agents. Each piece of work is a **topic** with a manager agent and the
jcode sessions it starts. The hub stores every change as an event and serves a web UI that shows what
needs you. The hub is one Elixir/OTP node. This repo also holds `jcode/`, a snapshot of the jcode Rust
agent and its supervisor (see [jcode/README.md](jcode/README.md)).

## What it looks like

A session page in the web UI, at desktop width and on a 390 px phone screen. The desktop image shows the
session pane only.

![Session page at desktop width](docs/readme/session-main-pane.png)

![Session page on a 390 px phone](docs/readme/session-phone.png)

## What you see

- **Topics.** One topic per piece of work, opened from a folder with `pjcode`. `pjcode` attaches the jcode TUI
  to the topic's manager session. Each session runs as a jcode daemon on the edge machine that hosts it.
- **Attention pages** in the web UI (port 8442). The home page lists sessions. `/needs` holds the decisions
  and quick approvals that wait for you. `/findings` shows what each session found, as claims and reports.
  `/loose` lists open sessions you have not been back to. `/activity` shows where your time went, by day.
  `/health` returns node health as JSON.
- **Closing.** `pjcode close <slug>` closes a topic: its sessions are interrupted and their daemons are reaped.
  Reopening the topic resumes them. Quitting the TUI you opened also closes the topic, once no other TUI of
  that topic is open. A presence file older than 20 s counts as gone (`bin/polianka-leave`).
- **Worktrees.** Builds work in git worktrees under `dev/worktrees/<name>`, never in the shared checkout.
- **Approvals.** Commands outside the session sandbox go through the broker and wait for approval. See
  `docs/approvals.md` and `docs/access.md`.

## How it is built

One BEAM node, `polianka@127.0.0.1`, runs as the systemd user unit `polianka-elixir`. The web UI is on
port 8442, with tailnet HTTPS through `tailscale serve`. The node has two roles (`Polianka.Roles`):

- **core** owns the data: the event store (`core.db`, SQLite WAL), the per-topic projection, the read model,
  the web UI and the tool calls agents make.
- **edge** owns the processes on a machine: jcode daemons and their session servers, the sandbox, git
  worktrees, the broker and the egress proxy.

The roles talk through `Polianka.EdgeLink`. On one machine the link is in-node (`EdgeLink.Local`). A remote
edge connects by websocket to `/ws/edge` (`EdgeLink.Client`).

Each topic runs in its own processes (`Topic.Cell` on core, `TopicEdge` on edge), so a slow topic does not
hold up another. jcode daemons are detached from the node, so a node restart leaves running turns alone.
After a restart, topics come back four at a time and sessions reattach in batches.

Details: [docs/architecture.md](docs/architecture.md).

## Use it from a folder

```bash
bin/pjcode                       # picker: this folder's topics, or type a new name
bin/pjcode <slug>                # open or create a topic and run the jcode TUI on its manager
bin/pjcode <slug> --headless     # same, without the TUI
bin/pjcode close [<slug>]        # close a topic
bin/pjcode topics --json [--cwd DIR]
```

- `bin/pjcode` opens the topic on the hub. `bin/polianka-jcode` is an alias for it.
- `bin/pjcode-pick` is the interactive picker that `pjcode` shows with no slug.
- `bin/polianka` is the thin client of the local edge node. Its `topic` verbs (`open`, `attach`, `close`, `list`) are what `pjcode` calls.
- `bin/polianka-host` starts, stops and reports the optional local host node (below).

## Host node (opt-in, off by default)

A second, small polianka node on the same machine can run topics for folders the live node does not own. It
connects out to the hub like a remote edge. It is off by default. Without the opt-in file, `pjcode` makes one call
to the live node and nothing else.

```bash
scripts/host-node-enable.sh check      # read-only: state and what enable would do
scripts/host-node-enable.sh enable     # writes ~/.config/polianka/host-node.env, restarts the live node
scripts/host-node-enable.sh rollback   # removes that file, stops the host node, restarts the live node
bin/polianka-host status               # up <n> linked, or down
```

Read the script before you run it. Details and prerequisites: [docs/host-node.md](docs/host-node.md).

## Quick commands

The toolchain (Erlang, Elixir, sqlite, git) comes from pixi. Prefix commands with `pixi run`, or work inside
`pixi shell`.

```bash
mix deps.get
MIX_ENV=test mix test                  # partitioned suite, 8 BEAMs
MIX_ENV=test mix test test/x_test.exs  # one file
mix lint                               # format, credo diff, size, boundaries, ...
MIX_ENV=test mix safety                # state shapes, contracts, parity, upgrade, release deps
scripts/land_check.sh                  # lint and suite, before landing
scripts/hot-reload.sh                  # deploy main: hot load or restart, decided for you
```

Builds and releases go to node-local disk (`/nvme1/<user>/polianka-build/elixir`, see
`scripts/build-env.sh`), not the NFS checkout. Live data is in `/nvme1/karashchukl/polianka-data`. Never open
the live `core.db`. Use `scripts/db-snapshot.sh`.

## Docs

Read only the doc you need. Each starts with a one-line summary.

| Doc | For |
|---|---|
| [AGENTS.md](AGENTS.md) | rules for agents working in this repo |
| [docs/architecture.md](docs/architecture.md) | supervision, topic cells, events, read model, commands, sessions, access, worktrees, web |
| [docs/adding-features.md](docs/adding-features.md) | where new code goes, tests, landing, checks on the live node |
| [docs/debugging.md](docs/debugging.md) | triage order, logs, rpc, procedures per symptom |
| [docs/deploy.md](docs/deploy.md) | hot reload vs restart, scripts, after-deploy checks, rollback |
| [docs/testing.md](docs/testing.md) | the suite, flaky tests, gates before landing |
| [docs/lint.md](docs/lint.md) | the lint gate |
| [docs/lessons.md](docs/lessons.md) | past bug classes with commit shas |
| [docs/access.md](docs/access.md), [landlock.md](docs/landlock.md), [egress.md](docs/egress.md), [approvals.md](docs/approvals.md) | session sandbox and what waits for you |
| [docs/host-node.md](docs/host-node.md) | the optional local host node |
| [docs/config.md](docs/config.md) | every config key (generated by `mix config.docs`) |
| [docs/read-pool.md](docs/read-pool.md), [cold-start.md](docs/cold-start.md), [hot-load-audit.md](docs/hot-load-audit.md), [tools-proj-reads.md](docs/tools-proj-reads.md) | design notes for one area |

History, not current design: `docs/history/`, `docs/parity-checklist.md`.

## Roles

Each session has a role, and each role gets its own set of tools. The roles are defined under the `roles` key in
`lib/polianka/tools/defs.json`: `manager` (runs the topic), `thread`, `builder` (builds a spec or fix in a worktree),
`worker`, `operator`, `reviewer`, `studio`, and `treevee_init`.
