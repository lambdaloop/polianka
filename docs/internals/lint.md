# Lint and land check

> What `mix lint` runs and how to clear each step. Budget: 700 tokens.

`mix lint` is the land check's cheap half. It runs, in order:

| step | what it stops |
| --- | --- |
| `lint.format --since main` | unformatted code in the files changed since the merge base (`.formatter.exs`, line length 120; the tree-wide format commit is in `.git-blame-ignore-revs`); the whole tree when the diff touches a `.formatter.exs`, `mix.exs`, `mix.lock` or `pixi.*` |
| `lint.credo --base main --strict` | new Credo issues in changed code: `credo diff` against the merge base, read from a `git archive` export instead of a clone (skipped while main has no `.credo.exs`) |
| `lint.size --since main` | a new or grown function over 40 lines, a module over 800 lines that grew |
| `lint.boundary` | a new call from a core module into an edge module (allow list: `lint/boundary_allow.exs`, each entry has a reason) |
| `lint.comments --since main` | advisory: added comments that narrate provenance (commit ids, tracker ids, dates) |
| `lint.robust` | a file with more `:infinity` timeouts, `Process.sleep`, unsupervised spawns, `GenServer.call/2`, silent `rescue _` or `File.write` than `lint/robust_baseline.exs` allows |
| `lint.conflicts` | leftover merge conflict markers |
| `config.docs --check` | `docs/config.md` out of date with `Polianka.Config.Schema` |
| `polianka.lint` | `to_string` on ledger values, bare `rescue`, direct `Application.get_env(:polianka, ...)` outside `Polianka.Config` |

Lowering a baseline count is always fine: run `mix lint.robust --write-baseline` after removing a construct so it can not creep back.

## Land

`hub_worktree land` runs a check before it moves main. A `check` argument wins (two minute limit). With none, the repo's own check runs
(one hour limit): git config `polianka.landcheck` in the release checkout, else the tree's `scripts/land_check.sh`.
`scripts/land_check.sh` fails when `main` has no merge base with HEAD (shallow clone), runs `mix lint`, then
`scripts/test_partitioned.sh` (which includes `test/upgrade`).

`scripts/ci.sh` runs the same gates plus compile, state shapes, xref, sobelow and the safety nets.

## Format

The format gate is on (81de7ccc): `mix lint.format` (`mix format --check-formatted` on the changed files) runs first in `mix lint`. Run
`mix format` before you commit. For blame, run `git config blame.ignoreRevsFile .git-blame-ignore-revs`
once per checkout. The formatter was once not idempotent in one pass (4a7cf59); if the check still
fails right after `mix format`, run it a second time.
