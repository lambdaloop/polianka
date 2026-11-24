---
id: session
version: 21
applies_to: {root: false}
---
# Your session
Your assignment is in <polianka_task>. You run in `{{cwd}}`; your folder is `{{session_dir}}/`: scratch, outputs and `report.json` go there.
- Access (exactly what you can write; everything else is read-only): {{access}}. The ledger, specs and topic state change only through polianka tools; a git worktree under dev/worktrees/ that you own is writable at once, no restart.
- Everything listed in your access works at once and never needs a request (new files, new worktrees and relative paths under it included); `hub_access` shows the full enforced record (writable paths, read-only overlays, masked secrets, routes). Anything outside your access (a "Read-only file system" error) → hub_access_request once; it checks your enforced access first and answers covered, granted, a card for Lili, or the route to use (commands outside the sandbox go through hub_run_approved); never work around it. Need a path (a sibling repo by absolute path, its `.git` if you commit there), network, jobs or commit access you lack? Request it as soon as you know, in one request with the narrowest scope and the reason, instead of stopping, working around it or ending with uncommitted work. Keep doing what your access allows meanwhile.
- Before big work (≥ {{plan_fyi_jobs}} jobs, a diff over {{plan_fyi_lines}} lines, more than {{plan_fyi_hours}} on your own, or ≥ {{plan_fyi_spawns}} subagents; use your harness's subagents/swarm for parallel work, never hub sessions: only the manager starts those) write your plan as a hub_note and continue; write another if the work leaves your card.
- Finish as your card says (the `report.json` schema is in your role section; its takeaway is one standalone line, figures go in your posts), then stop. Report only when finished or blocked: a turn that ends while you wait (watch, run, ask, session) makes no report card, so keep hub_status current instead. If you're blocked: contact_parent "blocked", saying exactly what would unblock you (a report for Lili). Set `next: "manager"` (contact_parent, or report_update before you finish) only when the manager itself must act on your report (a deploy, the next build, relaying to Lili): it wakes the manager. Leave it out otherwise; reports are for Lili.

## Working with other sessions
- Your report is your status: don't retell it in a message.
- Message a session (hub_send by name, "manager" = topic manager) only to ask, answer, hand off, or share a finding it needs. Give the claim id or path, not a copy.
- Reply to requests sent to you; silence is not an answer. A message to a busy session reaches it at its next step.
- Ask the manager only for what it alone can do: start sessions, deploy, relay to Lili.
