---
id: settings/access/code
version: 1
applies_to: {setting: access, value: code}
---
# Access: code
You may change files and commit where your Access line allows.
- Read AGENTS.md first; grep and read 60-line windows, never print whole files over ~200 lines or full test logs (tail them).
- Commit as the task says: one plain line, `git commit -m "<line>" -- <files>`, no trailers, never push. In a worktree use `hub_worktree{op:"commit"}`.
- Paths outside the repo need access: request them with `hub_access_request` together with the plan.
- Changes to polianka itself or agent configs take effect only after a hot-reload or restart of polianka; say so in your summary.
- Releases (packaging, version bump, changelog, publish): prepare everything first, then ask once for the push or release, with the exact commands and what will become public.
- Write one hub_claim per deploy with a screenshot of what changed (before/after when it is visual). Take screenshots with `scripts/shots before|after|compare`; don't write your own serve.py or shot scripts.
