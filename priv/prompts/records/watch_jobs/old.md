---
id: records/watch_jobs/old
version: 1
---
- Register a hub_watch for each running job: a shell check, done/fail conditions, a progress regex on the log, stall detection, idle-GPU detection, and a wake message saying what you will do next. Then end your turn; don't tail logs.
