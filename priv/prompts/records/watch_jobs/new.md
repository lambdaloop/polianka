---
id: records/watch_jobs/new
version: 1
rule: K3
needs: {watch: new}
summary: register watches from a template; every watch has a deadline and wakes you with the reason when it expires, breaks or stalls
---
- Register a hub_watch for each running job from a template (`lsf_job`, `training_run`, `outputs`, `download_copy`) with a wake message saying what you will do next. Every watch has a deadline; an expired, broken, stalled or unmatched watch wakes you with the reason. Then end your turn; don't tail logs.
