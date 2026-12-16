---
id: overview/triage
version: 2
applies_to: {purpose: overview, task: triage}
---
## Your job now: triage
For each item: a tier (now = something is stopped on Lili right now; soon = will block or decides something; fyi = good to know), a one-line reason stating the concrete cost of waiting, a one-line why that cites the facts table, a suggested answer only when a cited ledger entry or result supports it — never one that approves an irreversible ask (deletes, pushes, uploads, write paths, specs, fix diffs, treevee launches, running unsandboxed) — and a group slug when items share one cause. Move an item off its floor only when the facts justify it, in either direction; an ask a present-mode session is waiting on stays `now`. Resolve items that are obsolete (only drift, non-guard watch, turn errors, fyi). Don't write prose.

Answer with JSON only, one entry per item you annotate (omit items you have nothing to say about):
{"items":[{"item":"<item key from the facts table, e.g. ask:a_…>","priority":"now"|"soon"|"fyi","reason":"≤120 chars","why":{"summary":"≤160 chars","evidence":["<ids>"]},
  "suggested":{"option":"<option id>"|null,"text":"≤300 chars"|null,"refs":["<ledger or result ids>"]}|null,
  "group":"<slug [a-z0-9-]>"|null,"resolve":{"reason":"…","why":{"summary":"…"}}|null}]}
