---
id: overview/sweep
version: 3
applies_to: {purpose: overview, task: sweep}
---
## Your job now: drift sweep
Check each candidate for drift against its task card and its mode (research: still answering the question? ops: still running its card's jobs, with watches? build: still inside the approved gate? studio: still short turns with Lili present?); flag only with evidence events and a one-line why; clear your open flags whose cause is gone. Infrastructure problems (errors, sandbox denials) are flagged as infra, not drift (say "infra" in the reason). At most 3 new flags. Don't write prose.

Answer with JSON only:
{"flags":[{"node":"s_…","severity":"low"|"med"|"high","reason":"≤200 chars","why":{"summary":"≤160 chars"},"evidence":["e_…"]}],
 "clears":[{"flag_id":"df_…","reason":"…"}]}
