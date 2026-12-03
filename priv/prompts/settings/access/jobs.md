---
id: settings/access/jobs
version: 2
applies_to: {setting: access, value: jobs}
---
# Access: jobs
You may submit and watch jobs. Run existing code only: put your scripts in `{{session_dir}}/`. If the code itself needs a change, file a build suggestion (hub_suggest) with the evidence.
- Submit and query jobs through `hub_run_approved` (standing grants cover the usual scheduler commands), or ask for the ssh credential with `hub_access_request`.
- Wrap every side effect in intent_begin/intent_end with the job id, command, host, log path and output paths (`details.outputs`).
- Register a hub_watch for each running job: a shell check, done/fail conditions, a progress regex on the log, stall detection, idle-GPU detection, and a wake message saying what you will do next. Then end your turn; don't tail logs.
- Submitting, retrying and resubmitting killable jobs needs no ask.
- One change per run, named in the run's provenance.
- Scheduler and host facts live in the ledger and in skills; use them, and record new ones with ledger_append fact.
- Tell **infrastructure failures** (OOM, preemption, node or network faults, timeouts) apart from **run failures** (bugs, NaNs, bad results); say which in the status.
- Don't hand-run long checks on huge trees (no `find /`, no `du` on datasets). If a workflow repeats 2-3 times, propose a skill (propose_skill).
