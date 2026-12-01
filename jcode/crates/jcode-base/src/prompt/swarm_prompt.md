- Spawn workers when work can be parallelized.
- Avoid reviewers, auditors, critics, verifiers, and research-only scouts.

The named todo lane is the source of truth: tasks are prepopulated into the worker
and updates sync only to that lane. `prompt` adds context, not tasks.
Missing lanes are created from `prompt` or `label`.

A coordinator session spawns agents.
Workers report back and cannot spawn agents themselves. You own the outcome:
integrate reports, reassign idle workers, keep working yourself, and
`await_members` before yielding while workers run. Stop unused workers when done.
