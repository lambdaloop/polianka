# polianka-elixir

Polianka is a hub for AI coding agents. Each piece of work is a **topic** with a manager agent and the
jcode sessions it starts. The hub stores every change as an event and serves a web page that shows what
needs you. It runs as one Elixir/OTP node. This repo also holds [`jcode/`](jcode/README.md), a snapshot of
the jcode Rust agent and its supervisor.

**New here?** Read [Using Polianka](docs/README.md), starting with
[what it is](docs/what-is-polianka.md) and [your first 10 minutes](docs/first-10-minutes.md).

## What it looks like

A session page in the web UI, at desktop width and on a 390 px phone screen. The desktop image shows the
session pane only.

![Session page at desktop width](docs/readme/session-main-pane.png)

![Session page on a 390 px phone](docs/readme/session-phone.png)

## Install

On a Linux x86_64 machine with a systemd user session, from a clone of this repo:

```bash
scripts/doctor.sh      # what is missing, and how to fix it (changes nothing)
scripts/install.sh     # toolchain, release, systemd user unit, launchers in ~/.local/bin
```

The installer is safe to run again, and keeps an existing unit unless you pass `--force-unit`. It listens
on `127.0.0.1:8452` and keeps data in `var/data`; change that with `--port N`, `--bind ADDR` (for example
`0.0.0.0`, then put TLS or a proxy in front) and `--data DIR`. With no systemd, `--no-systemd` starts the hub
detached instead. `--dry-run` prints the steps without doing them.

When it is done, open `http://127.0.0.1:8452/login`. While there is no account yet, the page asks for a
setup token: paste the one in `<data dir>/setup_token` and pick a username and password.

Sessions need **jcode**, the fork in [`jcode/`](jcode/README.md). If `scripts/doctor.sh` warns that it is
missing, build it (`cd jcode && cargo build --release -p jcode`), put `target/release/jcode` on your PATH,
and run the installer again.

### Add a second machine

Topics can run on other machines that report to the same hub. On the second machine, clone the repo,
build jcode, and run:

```bash
scripts/install.sh --node --hub https://your-hub.example   # release, launchers, then pairing
```

It installs no hub and no unit: it checks the machine (`scripts/doctor.sh --node`), builds the release,
links the launchers, and pairs with the hub (`polianka pair`, alias defaults to the short hostname). The
hub shows a code to approve. Keep the topics dir on a local disk: the node refuses one on NFS or another
network filesystem, since two machines must not share topic databases. Set `POLIANKA_TOPICS_DIR` to a
local dir, or `POLIANKA_ALLOW_NETWORK_TOPICS=1` if only this machine uses it.

On a machine with a node but no hub, open topics by name: `pjcode <name>` asks the hub which machine
holds that name. A new name is created on this machine; a topic held here opens here; a topic held by
another machine is refused with its name (`ssh` there and run `pjcode` there). The picker and the other
`polianka` commands need a hub on the machine, so they point you to the hub's web UI instead.

## Open a topic from a folder

Run `pjcode` in the folder you want to work on. It opens (or creates) a topic on the hub and attaches the
jcode TUI to the topic's manager.

```bash
bin/pjcode                       # picker: this folder's topics, or type a new name
bin/pjcode <slug>                # open or create a topic and run the jcode TUI on its manager
bin/pjcode <slug> --headless     # same, without the TUI
bin/pjcode close [<slug>]        # close a topic
bin/pjcode topics --json [--cwd DIR]
```

- `bin/polianka-jcode` is an alias for `bin/pjcode`; `bin/pjcode-pick` is the picker it shows with no slug.
- `bin/polianka` is the thin client of the local edge node. Its `topic` verbs (`open`, `attach`, `close`,
  `list`) are what `pjcode` calls.
- Closing a topic interrupts its sessions and reaps their daemons; reopening resumes them. Quitting the
  TUI you opened also closes the topic, once no other TUI of that topic is open.

See [Topics and sessions](docs/topics-and-sessions.md) for the full picture.

## What you see in the web UI

The web UI is on port 8452 unless you picked another one at install. The home page lists sessions.
`/needs` holds the decisions and quick approvals that wait for you. `/inbox` is the log of what happened,
with the quiet lines muted. `/activity` shows where your time went, by day. Each topic has its own pages
for results, the ledger, watches, cost, and settings; each session has a report page.

[Questions and answers](docs/questions-and-answers.md) and [Claims and reports](docs/claims-and-reports.md)
explain what you are looking at.

## The agent

The sessions run on **jcode**, a terminal coding agent. See [jcode/README.md](jcode/README.md) to install
and start it, and [using the jcode TUI](jcode/docs/using-the-tui.md) for the keys and commands.

## For builders

One BEAM node, `polianka@127.0.0.1`, runs as the systemd user unit `polianka-elixir`. It has two roles
(`Polianka.Roles`): **core** owns the data (the event store `core.db`, the per-topic projection, the read
model, the web UI, and the tool calls agents make); **edge** owns the processes on a machine (jcode daemons,
the sandbox, git worktrees, the broker, and the egress proxy). The roles talk through `Polianka.EdgeLink`
over a websocket. Each topic runs in its own processes, so a slow topic does not hold up another. jcode
daemons are detached from the node, so a node restart leaves running turns alone.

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
the live `core.db`; use `scripts/db-snapshot.sh`.

### Docs

| Doc | For |
|---|---|
| [docs/README.md](docs/README.md) | the user guide: start here to use Polianka |
| [AGENTS.md](AGENTS.md) | rules for agents working in this repo |
| [docs/architecture.md](docs/architecture.md) | supervision, topic cells, events, read model, sessions, access, worktrees, web |
| [docs/config.md](docs/config.md) | every config key (generated by `mix config.docs`) |
| [docs/internals/](docs/internals/) | engineering notes: adding features, debugging, deploy, testing, lint, access, approvals, egress, lessons, and design notes |

Each session has a role with its own tool set, defined under `roles` in `lib/polianka/tools/defs.json`:
`manager`, `thread`, `builder`, `worker`, `operator`, `reviewer`, `studio`, and `treevee_init`.