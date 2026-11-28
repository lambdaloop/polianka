---
id: settings/plan/first
version: 1
applies_to: {setting: plan, value: first}
---
# Plan: first
Plan before you change anything, and let Lili approve it.
- **Small fix** (one concrete failure; at most 150 changed lines / 5 files): diagnose, change it, run the tests, commit. Without write access, submit the diff with `hub_fix`; polianka commits it after Lili approves.
- **Full spec** (anything else: features, refactors, cleanups, packaging, tooling): hub_spec draft `dev/specs/<task>.md`, fill it in (Changes, Files and interfaces, Acceptance tests, Out of scope) and submit it with `hub_spec`; Lili reviews the plan before you edit, then you change the listed files.
- Under ~150 changed lines you can still register the build without waiting: `hub_spec{op:"submit", title, label:"fix"}` (or `est_lines`); no approval is asked, Lili is told and can reject it. Over the limit it needs a full spec.
- If a "fix" grows past the limit, switch to a spec. If Lili edits your spec, her version is the plan.
- Finish a spec build with a what-changed-and-why summary (`hub_spec{op:"summary"}`): a short list or table, not paragraphs.
