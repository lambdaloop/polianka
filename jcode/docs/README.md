# jcode Docs

Two shelves: **using jcode** (start here if you just want to get things done) and
the **engineering reference** (how the system is built). Historical records live
under `internals/`.

## Using jcode

- [Using the TUI](using-the-tui.md): start, talk, commands, resume, colors.
- [Models and providers](models-and-providers.md): sign in, pick a model, add a
  provider.
- [Troubleshooting](troubleshooting.md): symptom-by-symptom fixes.

## Everyday reference

- Accounts and routing: [ACCOUNT_ROUTING.md](ACCOUNT_ROUTING.md)
- Resuming sessions: [RESUME_BEHAVIOR.md](RESUME_BEHAVIOR.md)
- Newlines and Shift+Enter: [SHIFT_ENTER.md](SHIFT_ENTER.md)
- Shortcut conflicts: [KEYMAP_CONFLICTS.md](KEYMAP_CONFLICTS.md)
- Colors: [TUI_COLOR_CONFIGURATION.md](TUI_COLOR_CONFIGURATION.md)
- Updates and channels: [UPDATE_CHANNELS.md](UPDATE_CHANNELS.md)
- Usage and limits: [MODEL_USAGE.md](MODEL_USAGE.md),
  [USAGE_LIMIT_ROUTING.md](USAGE_LIMIT_ROUTING.md)
- Long conversations: [CONTEXT_FOLDING.md](CONTEXT_FOLDING.md)
- Windows: [WINDOWS.md](WINDOWS.md)
- Terminals: [TERMINAL_CAPABILITIES.md](TERMINAL_CAPABILITIES.md)

## Tools and extensions

- [HARNESS.md](HARNESS.md), [HOOKS.md](HOOKS.md), [SPAWN_HOOK.md](SPAWN_HOOK.md)
- [MCP_REMOTE.md](MCP_REMOTE.md), [WRAPPERS.md](WRAPPERS.md)
- [RUNTIME_COMMANDS.md](RUNTIME_COMMANDS.md), [PANELS.md](PANELS.md)
- Providers: [PROVIDER_DOCTOR.md](PROVIDER_DOCTOR.md),
  [AWS_BEDROCK_PROVIDER.md](AWS_BEDROCK_PROVIDER.md),
  [CONIFER_PROVIDER.md](CONIFER_PROVIDER.md)
- Supervisor recovery: [SUPERVISOR_RECOVERY.md](SUPERVISOR_RECOVERY.md)

## Engineering reference

- Architecture: [SERVER_ARCHITECTURE.md](SERVER_ARCHITECTURE.md),
  [MODULAR_ARCHITECTURE_RFC.md](MODULAR_ARCHITECTURE_RFC.md),
  [CRATE_OWNERSHIP_BOUNDARIES.md](CRATE_OWNERSHIP_BOUNDARIES.md),
  [MULTI_SESSION_CLIENT_ARCHITECTURE.md](MULTI_SESSION_CLIENT_ARCHITECTURE.md)
- Swarm: [SWARM_ARCHITECTURE.md](SWARM_ARCHITECTURE.md)
- Memory: [MEMORY_ARCHITECTURE.md](MEMORY_ARCHITECTURE.md),
  [MEMORY_BUDGET.md](MEMORY_BUDGET.md),
  [MEMORY_INCIDENT_RUNBOOK.md](MEMORY_INCIDENT_RUNBOOK.md)
- Safety and sessions: [SAFETY_SYSTEM.md](SAFETY_SYSTEM.md),
  [SESSION_HIBERNATION.md](SESSION_HIBERNATION.md),
  [SESSION_RUNTIME_OWNERSHIP.md](SESSION_RUNTIME_OWNERSHIP.md)
- Quality: [REFACTORING.md](REFACTORING.md)

The rest of `docs/` holds feature and behavior notes; browse the directory for a
specific topic.

## Internals

Point-in-time records, kept for history and not kept up to date. They live under
`internals/` and are not bundled into the jcode binary:

- `internals/audits/`: reviews and audits.
- `internals/benchmarks/`, `internals/discovery-baselines/`,
  `internals/evidence/`: measurements and their raw evidence.
- `internals/plans/`, `internals/proposals/`: roadmaps and design proposals, some
  stale or unimplemented.
- `internals/dev/`: developer process and testing notes.
- `internals/releases/`, `internals/sponsors/`: release and sponsor records.

## Conventions

- Docs describing current behavior live at the top level and are bundled into
  jcode (for `/docs` and search). Anything historical or speculative goes under
  `internals/`.
- Prefer updating an existing doc over adding a near-duplicate.
- The repo root holds only meta files (README, CONTRIBUTING, AGENTS, LICENSE and
  similar); everything else lives here.