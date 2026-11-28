# Agents working on polianka-elixir

> Rules for build sessions; the details live in `docs/`. Budget: 100 lines.

Read `README.md`, then the doc for your change: `docs/adding-features.md` for new work,
`docs/debugging.md` for a bug. `docs/lessons.md` lists the bug classes that keep coming back.

## Before you write code

- Name the owner process of the state you touch (`docs/architecture.md`, supervision tables). Topic
  state is written only by its `Topic.Server`/`Topic.Writer`, session rows only by
  `Edge.SessionTable`, topic edge state only by its `TopicEdge`. Do not add a second writer, and do
  not add work to a process that every request passes through.
- Decide hot load or restart now (`docs/deploy.md`). If a process state changes shape, bump `@vsn`
  and write `code_change/3` for every older shape, plus a test in `test/upgrade`.
- For anything that delivers, resends or replays a message: one identity per message end to end
  (the command id), and say in the spec what happens on reconnect, relaunch and node restart.

## While you work

- Work in your worktree, never in the main checkout. Commit with `hub_worktree commit`, land with
  `hub_worktree land`.
- Reproduce the bug in a test first. Use `TestWait.until`, never `Process.sleep` to wait for state.
  Each test gets its own tmp dirs.
- No blocking IO, git, sqlite or `System.cmd` inside a shared GenServer callback: use
  `Slow.run_io` or a task under `Polianka.Tasks` with a timeout. A timeout means busy, not failed.
- Parse at the boundary (jcode frames, tool arguments, config) into structs and fail loudly on
  unknown shapes. Never `rescue _ -> nil`.
- Dev and test dependencies are not in the release: no `Jason` in `lib/` (use stdlib `JSON`).
  `test/release/runtime_deps_test.exs` checks this.
- Log each delivery hop with the command id; a failure must be visible in `/health` or the log.

## Before landing

Gates by change: `docs/testing.md`, "Gates" (docs only: none; anything that ships:
`scripts/land_check.sh`). Before calling a failure unrelated, run it on unchanged main.

## After deploy

The change is not done when the tests pass. Check the live node: the running release sha
(`readlink` of `current`), `var/hot-reload.log` (hot load or restart, and why), and for UI changes the page
itself with `hub_view_cookie` and `scripts/live_ui_check.sh` or `scripts/shots.py`. If a bug is
"still there", first check whether it is the data or only the display (`docs/debugging.md`).

## Commits

One plain line describing the change. Small commits, one concern each.
