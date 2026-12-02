# jcode in polianka-elixir

This directory is a snapshot of [jcode](https://github.com/1jehuang/jcode), the Rust coding agent, taken at upstream
commit `e0a3dff93` and added here in `ade38b93`. It is plain files, not a submodule. Polianka builds, checks and
deploys jcode from this copy. The standalone jcode repo is frozen: change this copy in polianka-elixir.

jcode runs without polianka. Polianka adds two optional parts: a supervisor that parents the jcode server, and a link
from the local polianka host node to that supervisor. Without them, jcode starts its server plain, as it did before.

## What is here

| Path | What |
|---|---|
| `src/`, `crates/` | the jcode CLI, TUI and server (Rust). `src/cli/dispatch.rs` starts the server and decides about the supervisor |
| `crates/jcode-supervisor-protocol` | Rust side of the supervisor protocol, with fixtures |
| `elixir/jcode_supervisor` | the supervisor: an Elixir OTP release that runs the jcode server as its child |
| `elixir/jcode_protocol` | Elixir side of the supervisor protocol |
| `protocol/` | `supervisor.v1.schema.json`, the source of truth for the protocol, and its README |
| `docs/` | design notes, the upstream docs index (`docs/README.md`) and `SUPERVISOR_RECOVERY.md` |
| `scripts/`, `packaging/`, `.github/` | build, install and CI helpers from upstream |

Design notes: [SERVER_ARCHITECTURE.md](docs/SERVER_ARCHITECTURE.md), [SWARM_ARCHITECTURE.md](docs/SWARM_ARCHITECTURE.md),
[SAFETY_SYSTEM.md](docs/SAFETY_SYSTEM.md), [SESSION_HIBERNATION.md](docs/SESSION_HIBERNATION.md),
[WRAPPERS.md](docs/WRAPPERS.md), [HARNESS.md](docs/HARNESS.md), [CONTEXT_FOLDING.md](docs/CONTEXT_FOLDING.md).

Upstream's install, provider and benchmark text is not carried here. For upstream's own docs index, see
[docs/README.md](docs/README.md).

## Supervisor

The supervisor is on by default. jcode uses it when `jcode-supervisor/` sits beside the build, at
`~/.jcode/builds/versions/<version>/jcode-supervisor/`. Under it, the server's background commands, scheduled tasks
and swarm workers are tracked by the supervisor, and results wait in an outbox until a client can receive them.
Reloads go through the supervisor too, and a failed supervised reload is marked with its reason.

| Setting | Effect |
|---|---|
| nothing (default) | supervised, if `jcode-supervisor/` exists beside the build |
| `JCODE_NO_SUPERVISOR=1` | off for a jcode you start yourself. Any value works |
| rename `jcode-supervisor` to `jcode-supervisor.off` | off for every jcode on the machine, including hub sessions. The hub strips inherited `JCODE_*` variables, so the env var does not reach them. Reversible |
| `JCODE_SUPERVISOR_BIN=<path>` | use this supervisor binary |

If the supervised server fails to start, jcode logs a warning and starts an unsupervised server. If the supervised
server never becomes ready, the supervisor is stopped.

Deploys install the supervisor. To deploy without it, from the repo root:

```bash
JCODE_SUPERVISOR_INSTALL=0 scripts/deploy-jcode.sh <jcode dir> <sha>
```

Recovery steps, with the rename and revert commands: [docs/SUPERVISOR_RECOVERY.md](docs/SUPERVISOR_RECOVERY.md).

The local polianka host node can link to the supervisor. The link is opt-in, set through the host node's env file
(`POLIANKA_JCODE_SUPERVISOR`, see `bin/polianka-host`). It carries stop requests, the work list and events over a
token-checked socket. See [docs/host-node.md](../docs/host-node.md).

## Protocol

The supervisor protocol has two channels, described by one schema:

- **Channel A:** the jcode Rust server and its Elixir parent.
- **Channel B:** the Elixir parent and the polianka host node.

Frames are NDJSON with `v: 1`, and three kinds: `req`, `res` and `ev`. Drift tests keep the Rust crate, the Elixir
library and the schema in step. Details: [protocol/README.md](protocol/README.md).

## Build and test

From this directory:

```bash
scripts/dev_cargo.sh build --profile selfdev -p jcode --bin jcode   # binary: target/selfdev/jcode
cargo test -p jcode-supervisor-protocol
```

Plain `cargo build` with the same arguments also works. `elixir/jcode_supervisor` and `elixir/jcode_protocol` are
separate mix projects, each with its own `mix.exs`.

## Installed binaries

| Path | What |
|---|---|
| `~/.local/bin/jcode` | launcher, on `PATH` (`~/.local/bin` must come before `~/.cargo/bin`) |
| `~/.jcode/builds/current/jcode` | source build channel: self-dev builds point here |
| `~/.jcode/builds/stable/jcode` | stable release channel |
| `~/.jcode/builds/versions/<version>/jcode` | immutable builds. The supervisor directory sits beside them |

## Changes from upstream

Commits on top of the snapshot, grouped by what they add:

- Snapshot, hidden config, CI and skills: `ade38b93`, `ea423bbc`.
- Shared supervisor protocol, with schema, fixtures and drift tests: `435410f7`.
- Supervisor as process parent, with supervised reload: `9600a43b`, `d7672209`, `676655c2`.
- Background commands, wakes, swarm workers and scheduled tasks under the supervisor: `5589d88f`, `b5d5e8fe`,
  `73bb9df2`, `7598e7a3`.
- Opt-in polianka host link to the supervisor: `72ff1cd1`.
- Supervisor installed by default, with the recovery guide and its fixes: `82727ea9`, `a3daab1c`, `7af1c11b`,
  `e896ec58`.

## Contributing and license

[LICENSE](LICENSE) and [CONTRIBUTING.md](CONTRIBUTING.md) are upstream's. [AGENTS.md](AGENTS.md) carries the
frozen-repo note and the rules for agents working on jcode.
