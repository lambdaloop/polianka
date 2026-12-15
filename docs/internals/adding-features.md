# Adding a feature

> Checklist from idea to live: owner, identity, hot-load decision, where code goes, tests, land and check. Budget: 1500 tokens.

## 1. Before you write code

- **Find the owner.** Every fact has one writer process (architecture.md, "Data"). New state
  goes into the projection of that writer, never into a second cache next to it. Duplicated
  state that drifts (UI vs server, registry vs live) was the largest bug class.
- **Name the identity.** If the feature moves something between page, hub, queue and jcode,
  decide its id up front (command id end to end) and where it is acked. Several rounds of
  duplicate bubbles came from matching by text and time.
- **Say whether it can hot-load.** Adding a field to a process state, a child to a supervisor, or a
  dependency to `mix.exs` needs a restart or a `code_change` (docs/deploy.md). Write that in the
  spec, not in the final report.
- **Spec it** (`dev/specs/<task>.md` in jcode): Changes, Files, Acceptance tests, Out of scope.

## 2. Where code goes

| You are adding | Put it in | Notes |
|---|---|---|
| A new event type | `lib/polianka/events/` + the fold in `lib/polianka/projection/` | Upcast old shapes, add the struct to the boundary parsers (step 04), run `mix replay.check` |
| A topic-level action | `Topic.Server` handler + `Topic.Write` | Single writer. Slow IO goes to `Polianka.Tasks`, never inline |
| A hub tool (`hub_*`) | `lib/polianka/tools/` + `lib/polianka/tools/defs.json` | Per-topic dispatch (`Tools.Dispatch`), no global handler |
| A command to a session | `Commands.Queue` → `Edge.Commands.*` family | Must produce `command.result`; retries keep the command id |
| Session/jcode behaviour | `lib/polianka/session/server/*` or the harness (`Harness.Jcode.*`) | Map every upstream status/ack explicitly, no catch-all |
| A page or component | `lib/polianka_web/live/` | Read from `Topic.Tables` (ETS), not by calling the topic process |
| A setting | `lib/polianka/config/schema/` | Read with `Config.get`, then `mix config.docs` updates docs/config.md |
| An access rule | `lib/polianka/access/` | One effective record (docs/access.md). Never compute access in a second place |

Size limit: modules stay under 800 lines (`mix lint.size`). Cross-area calls must respect
`mix lint.boundary`. Tests use `Polianka.TestWait` (`test/support/test_wait.ex`).

## 3. Process state rules

The rules are in `AGENTS.md` (owner, no IO in shared calls, timeout = busy, boundary parsing, no
`Jason`, loud failures) and `docs/deploy.md` (hot-loadable state).

## 4. Tests to add

- One test that fails before and passes after, in the area's test dir.
- For data from outside (jcode frames, ledger, reports, tool args): a parse test with maps,
  lists and nil where strings are expected.
- For delivery: a test that reconnects/relaunches/reloads mid-flight and asserts one input and one
  bubble per command id (`test/contract/delivery_test.exs`).
- For shared processes: a slow-dependency or fault test (`test/fault`, `test/latency`).
- For new state shapes: an upgrade test (`mix test.upgrade`; `mix upgrade.capture` records the
  previous shapes).
- For pages: a LiveView test plus a live browser check after deploy (section 6).
- No `Process.sleep` or wall-clock assertions. Wait on a condition (`TestWait.until`). Use
  `tmp_dir` (local disk), not shared paths. See docs/testing.md.

## 5. Gates, land, check live

1. Gates by change: `docs/testing.md`, "Gates". Land at 0 failures; "also fails on base" needs the test name.
2. `hub_worktree commit`, then `hub_worktree land`. The manager deploys the landed sha (`docs/deploy.md`).
3. Check live: `readlink` of the `current` release (named `<sha>-<time>`, under `var/releases/` or `$PE_RELEASES`), the last `var/hot-reload.log` verdict, and the real page (`scripts/live_ui_check.sh` or `scripts/shots.py`).
4. New host code: relaunch stale sessions (`scripts/relaunch-stale.sh`).

A feature is done when it works live, not when it is on main.
