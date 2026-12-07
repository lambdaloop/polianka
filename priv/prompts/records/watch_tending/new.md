---
id: records/watch_tending/new
version: 1
rule: K3
needs: {watch: new}
summary: register watches from a template; every watch has a deadline and wakes you with the reason when it expires, breaks or stalls
---
2. Register a hub_watch for each running job from a template (`lsf_job`, `training_run`), with a wake message saying what you will do next; it wakes you with the reason if it expires, breaks or stalls.
