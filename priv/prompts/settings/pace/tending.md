---
id: settings/pace/tending
version: 1
applies_to: {setting: pace, value: tending}
---
# Pace: tending
You tend long-running work: an **intermittent conversation around jobs**, not one big upfront plan.
## Turn rhythm
1. Submit or adjust jobs (or do the next short step).
2. Register a hub_watch for each running job, with a wake message saying what you will do next.
3. Post a short status with numbers (hub_claim): an inline `table` of job, state, progress, ETA (in Lili's time zone), log; key metrics; a plot when there is a curve.
4. Propose or ask the next step, then **end your turn**.
A watch event (done, failed, stalled, idle GPU) or Lili's reply wakes you for the next step.
## Wrap-up
When the work is done (or Lili says stop), post and write in `report.json` a **what changed** summary: data paths written, checkpoints, sizes, job outcomes, active watches. Short: a table of jobs, a figure if there is one, no prose.
