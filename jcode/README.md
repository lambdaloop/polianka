# jcode

jcode is an open-source coding agent for your terminal. You talk to it in plain
language; it reads your code, makes changes, runs commands, and shows you what it
did. Source: <https://github.com/1jehuang/jcode>.

## Install

macOS / Linux:

```bash
curl -fsSL https://jcode.sh/install | bash
```

Windows (PowerShell):

```powershell
irm https://jcode.sh/install.ps1 | iex
```

Both put `jcode` on your `PATH` (under `~/.local/bin` on Unix). Run `jcode update`
later to get a newer release.

## Start

```bash
cd /path/to/your/project
jcode
```

The first run signs you in to a model provider. Then type a request and press
Enter. The everyday guide is [using the TUI](docs/using-the-tui.md).

In this lab you normally start jcode through `pjcode`, which adds the hub, its
approvals and its reports. See the [hub guide](../docs/README.md) for that.

## The guide

- [Using the TUI](docs/using-the-tui.md): start, talk, commands, resume, colors.
- [Models and providers](docs/models-and-providers.md): pick a model, sign in.
- [Troubleshooting](docs/troubleshooting.md): when something looks wrong.
- [Docs index](docs/README.md): the full guide and the engineering reference.

## jcode in this lab

This directory is a snapshot of upstream jcode, taken at commit `e0a3dff93` and
added to polianka-elixir in `ade38b93`. It is plain files, not a submodule. The
standalone jcode repo is frozen: change this copy in polianka-elixir. Polianka
builds, checks and deploys jcode from here.

jcode runs on its own. Polianka adds an optional **supervisor** that parents the
jcode server so background commands, scheduled tasks and swarm workers survive a
reload, with results held in an outbox until a client can receive them. It is on
by default when `jcode-supervisor/` sits beside the build. If the supervised
server fails to start, jcode logs a warning and starts unsupervised.

Recovery steps and the on/off switches:
[docs/SUPERVISOR_RECOVERY.md](docs/SUPERVISOR_RECOVERY.md).

## For builders

Build and test from this directory:

```bash
scripts/dev_cargo.sh build --profile selfdev -p jcode --bin jcode   # target/selfdev/jcode
cargo test -p jcode-supervisor-protocol
```

Installed binaries:

| Path | What |
|---|---|
| `~/.local/bin/jcode` | launcher on `PATH` (before `~/.cargo/bin`) |
| `~/.jcode/builds/current/jcode` | source-build channel (self-dev builds) |
| `~/.jcode/builds/stable/jcode` | stable release channel |
| `~/.jcode/builds/versions/<version>/jcode` | immutable builds; supervisor sits beside them |

Design notes: [server architecture](docs/SERVER_ARCHITECTURE.md),
[swarm](docs/SWARM_ARCHITECTURE.md), [safety](docs/SAFETY_SYSTEM.md),
[session hibernation](docs/SESSION_HIBERNATION.md),
[wrappers](docs/WRAPPERS.md), [harness](docs/HARNESS.md),
[context folding](docs/CONTEXT_FOLDING.md). The supervisor protocol (NDJSON,
channels A and B) is specified in [protocol/README.md](protocol/README.md).

Supervisor switches:

| Setting | Effect |
|---|---|
| default | supervised if `jcode-supervisor/` exists beside the build |
| `JCODE_NO_SUPERVISOR=1` | off for a jcode you start yourself |
| rename `jcode-supervisor` to `jcode-supervisor.off` | off for every jcode on the machine, including hub sessions; reversible |
| `JCODE_SUPERVISOR_BIN=<path>` | use this supervisor binary |

To deploy without the supervisor, from the repo root:
`JCODE_SUPERVISOR_INSTALL=0 scripts/deploy-jcode.sh <jcode dir> <sha>`.

Changes from upstream, grouped: snapshot and config (`ade38b93`, `ea423bbc`);
shared supervisor protocol (`435410f7`); supervisor as parent with supervised
reload (`9600a43b`, `d7672209`, `676655c2`); background work under the supervisor
(`5589d88f`, `b5d5e8fe`, `73bb9df2`, `7598e7a3`); opt-in host link (`72ff1cd1`);
supervisor installed by default with recovery fixes (`82727ea9`, `a3daab1c`,
`7af1c11b`, `e896ec58`).

[LICENSE](LICENSE) and [CONTRIBUTING.md](CONTRIBUTING.md) are upstream's.
[AGENTS.md](AGENTS.md) carries the frozen-repo note and the rules for agents
working on jcode.