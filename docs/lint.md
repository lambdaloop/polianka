# Lint and land check

`mix lint` is the land check's cheap half. It runs, in order:

| step | what it stops |
| --- | --- |
| `credo diff --from-git-merge-base main --strict` | new Credo issues in changed code (skipped while main has no `.credo.exs`) |
| `lint.size --since main` | a new or grown function over 40 lines, a module over 800 lines that grew |
| `lint.boundary` | a new call from a core module into an edge module (allow list: `lint/boundary_allow.exs`, each entry has a reason) |
| `lint.comments --since main` | advisory: added comments that narrate provenance (commit ids, tracker ids, dates) |
| `lint.robust` | a file with more `:infinity` timeouts, `Process.sleep`, unsupervised spawns, `GenServer.call/2`, silent `rescue _` or `File.write` than `lint/robust_baseline.exs` allows |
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

`.formatter.exs` is in place. The tree-wide `mix format` commit is separate and changes nothing else. After it:

1. add its full sha to `.git-blame-ignore-revs` (`git config blame.ignoreRevsFile .git-blame-ignore-revs`),
2. put `{"format", ["--check-formatted"]}` first in `lint_alias/1` in `mix.exs`,
3. add `mix format --check-formatted` to `scripts/ci.sh`.

Open branches run `mix format` and merge main afterwards (the formatter is idempotent).
