# Rehearsal on a copy of the jcode topic

Rehearses the TS -> Elixir -> TS switch on a **copy** of the real jcode topic,
with real models, before doing it on jcode itself. The real topic, its folder
and the live data are never touched. See also docs/rehearsal.md.

## Files

- `scripts/rehearsal/jcode_copy.sh`: setup. Never contacts the node.
- `scripts/rehearsal/seed_export.py`: exports the jcode topic's events from the
  seed db `var/l1a_import/core.db` (opened read-only, `var/trial-*` refused),
  with ids remapped to a new topic.
- `scripts/rehearsal/seed.exs`: appends that export to the new topic (run via rpc).
- `scripts/rehearsal/rpc.sh`: `bin/polianka rpc` on the live release with its cookie.
- `scripts/rehearsal/checks.py`: the checklist (live or dry run).

## 1. Setup (no node needed)

    scripts/rehearsal/jcode_copy.sh            # [--stamp S] [--base DIR]

Creates `var/rehearsal/jcode-copy/<stamp>/`:

- `proj/`: a fresh git repo with `.pi/hub.json` (every action replaced by
  echo dry runs: `deploy {sha}` prints `rehearsal-deploy-dry-run <sha>`, plus
  `echo-check`) and `dev/` (specs, ledger, topic notes) without worktrees,
  `.polianka/` runtime state or the source session registry. The topic notes
  live under `dev/topics/rh-jcode-<stamp>`.
- `seed.jsonl`: the history to seed; `env.sh`; `commands.txt`: the exact rpc
  commands for the steps below.

## 2. Live run (the lead)

Run the lines of `commands.txt` in order:

1. launch the TS root (`polianka-jcode.mjs rh-jcode-<stamp> --headless`,
   detached via setsid from the node so it outlives the shell);
2. once the root is up, seed the history (`seed.exs`, idempotent: writes `.done`);
3. `python3 scripts/rehearsal/checks.py --live --dir <dir> [--model prov/id] [--alt-model prov/id]`.

Checks, each printed as `PASS`/`FAIL` with evidence and saved to `<dir>/result.json`:

| id | what |
|---|---|
| setup | TS root live, history seeded (seq >= `--min-seq`) |
| manager_ts | manager turn on TS |
| to_elixir | `Polianka.Adopt.to_elixir`, manager jsid kept |
| manager_elixir | manager turn on Elixir, TS turn still in the transcript |
| hub_spawn | manager hub_spawn, start card answered `start`, worker replies |
| access | worker access request, card answered `allow`, worker continues |
| send_steer_queue | send (`sleep 20`), steer and follow_up all answered |
| model_switch | worker model switched (opus<->sonnet or `--alt-model`), turn on it |
| host_restart | **Lili action**: the script pauses and prints the restart request while the worker is mid-turn |
| recovery | the interrupted turn finishes, manager answers after it |
| deploy_dry_run | manager runs `hub_action deploy`, the echo shows in `proj/actions/*.log` |
| back_to_ts | `Polianka.Adopt.to_ts`, live TS root, same jsid, manager turn |

Checks wait on state with deadlines (`--turn-timeout`, default 240 s); no fixed
sleeps. A check whose prerequisite failed is reported as `FAIL skipped: ...`.
`--only ID` runs single checks; `--non-interactive` fails the Lili step
instead of waiting.

## Dry run (no node)

    python3 scripts/rehearsal/checks.py --dry-run [--dir <dir>]
    python3 scripts/rehearsal/checks.py --dry-run --fault hub_spawn   # that check must FAIL

The dry run drives the same scenario against an in-memory simulated hub, so the
harness logic (waits, evidence, skips) can be checked anywhere.

## Cleanup

Switch back to TS (last check, or the manual line in `commands.txt`), stop the
root, and delete `var/rehearsal/jcode-copy/<stamp>/`. The copy topic stays in
the event store under its own slug.
