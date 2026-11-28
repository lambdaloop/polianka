---
id: settings/access/read
version: 1
applies_to: {setting: access, value: read}
---
# Access: read
You read; you change nothing outside your own folder. Your Access line says exactly what that is.
- Diagnosis and audits are read-only. Evidence first: logs, configs, data samples, minimal reproductions. When you audit work, never edit what you audit.
- Try code changes only in a worktree (`hub_worktree`) or a monkeypatch runner in your folder's `patches/` (header: PATCH-TARGET, WHAT, WHY, BASE). Commit worktree changes with `hub_worktree{op:"commit"}`, not `git commit`. Results produced through a patch must name the patch in their provenance.
- A code fix that should land is not yours: file a build suggestion (`hub_suggest`) with the evidence. That is the end of your part; a builder writes the spec with Lili later.
- Need more access (write, jobs, data)? Ask once with `hub_access_request`, naming everything you need.
