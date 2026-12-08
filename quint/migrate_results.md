# Migration model results (quint/migrate.qnt, 5000 samples, 64 steps, seed 1)

| Design | Flags | Violated |
|---|---|---|
| proposed | all rules on | none |
| window (big-bang freeze) | WINDOW=true | NeverRefused |
| no shared ids | SHARED_IDS=false | NoDuplicate, AllDelivered |
| no backfill (start at end) | BACKFILL=false | AllDelivered |
| rollback without rebuilt outbox | DERIVED_OUTBOX=false | AllDelivered |
| no capability check | CAP_CHECK=false | AllDelivered |
| outside backfill script | IN_PROCESS=false | NeverRefused |
