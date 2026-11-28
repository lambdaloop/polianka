# Cold start (p10cs)

> Cold start timings by phase on a seed database, and what was made lazy. Budget: 700 tokens.

Measured with `test/boot/cold_start.exs` on a copy of `var/l1a_import/core.db` (seed):
12 topics, 119,570 events. Times are ms from app start. `CS_LOAD=n` runs n concurrent
full-scan readers that compete with boot, which stands in for the contended live store.

| scenario | first topic page | topic list | tool handler ready | all topics |
|---|---|---|---|---|
| before, no checkpoint (full rebuild 8.4 s) | 2924 | 6154 | 9586 | 6305 |
| after, no checkpoint (full rebuild 8.6 s) | 2782 | 6091 | 9674 | 10691 |
| before, checkpoint | 2768 | 5385 | 1038 | 5424 |
| after, checkpoint | 3610 | 6682 | 1594 | 6796 |
| before, checkpoint + 4 loaders | 30689 | 5968 | 4045 | 89888 |
| after, checkpoint + 4 loaders | 20701 | 6561 | 4485 | 87274 |
| before, checkpoint + 8 loaders | 61193 | 7127 | 8534 | 169831 |
| after, checkpoint + 8 loaders | 39436 | 6970 | 7608 | 168119 |

## What changed
- ToolHandler (removed in step 05d, kept for history): each checkpoint row (header and every chunk) is read with its own retry,
  using exponential backoff (250 ms doubling up to 10 s) under a 10 min deadline.
  A transient error (timeout, `:starting`, down, locked) never falls back to a full rebuild.
  Only a truly invalid checkpoint (decode or hash failure) does. Past the deadline the
  process exits with `{:checkpoint_unreadable, reason}` and the supervisor retries.
  In the live logs, a checkpoint timeout led to a 48 s rebuild over 180K events. That path is now gone.
- Warmer: one topic at a time. It waits until `Core.Indexes` has rebuilt (`ready?/0`) and boot has
  settled. It orders topics most recent first, skips topics that demand already started,
  and before each start yields (up to 5 s) while on-demand starts are in flight or the
  store is slow. Demand starts (page, ext hello, command) never wait for the warmer.
- Under contention, the first page is 33-36% faster because the warmer no longer competes with it.

## Gaps
- With a quiet store, the first page (~3 s) and all topics (~6 s) are bound by topic
  replay reads. With loaders, all topics is bound by the store, which is lane p10st's read pool.
- The topic list page starts every topic itself (`already_running: 11` in the warmer
  stats). See the glue: it should list from the index without starting topics.
- Timing noise between runs is about ±0.8 s.
