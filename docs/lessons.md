# Lessons

> Past bug classes from 1790 commits and ~90 incident notes (11-21 to 11-28), with shas, and what slowed diagnosis. About 1 in 4 commits was a fix; counts ±15%, one category per commit. Budget: 3000 tokens.

## Bug classes, ranked by fix commits

| # | Root cause | ~Fixes | Typical symptom |
|---|---|---:|---|
| 1 | Hot reload kept old state, closures or assigns | 25 + 48-commit struct sweep | crash after deploy, "fix not live" |
| 2 | Duplicate, replayed or lost messages (several retry layers) | 45 | double bubbles, resent input after relaunch |
| 3 | Test flakiness: sleeps, short timeouts, shared tmp/env | 45 | red suite, "fails on base" |
| 4 | Slow work inside one shared process | 40 | hangs, 5 s call timeouts, sends stuck minutes |
| 5 | Display-only UI bugs (store was right) | 35 | lost patch, menus closing, notices as Lili bubbles |
| 6 | Lint, format and gate churn | 35 | "clear lint findings" commits after each split |
| 7 | Sandbox, access and grants | 25 | EROFS, refused resume, grant applied late |
| 8 | Daemon and session lifecycle | 25 | orphan daemons, ghost listeners, leaked sleep/sh |
| 9 | Data shape at boundaries (nil, map vs string) | 15 | crash on a map-valued field |
| 10 | Status or actor misclassified | 14 | agent message shown as Lili, starting shown idle |
| 11 | ETS ownership, torn reads, checkpoints | 12 | empty tables after a crash |
| 12 | Git, worktree and lock races | 12 | stale `index.lock`, wrong-repo worktree |
| 13 | Merge/rebase fallout, committed artefacts | 10 | lost router lines, `.mixhome` committed |
| 14 | Prod release deps and deploy config | 9 | release crash on Jason |
| 15 | Model catalog and config defaults | 6 | effort reverting to low, unknown model accepted |
| 16 | Time, clock and expiry | 5 | grants expiring after 24 h |

## 1. Hot reload vs restart

A hot load swaps code but keeps every running process's state. Maps grew fields the old code
never wrote, stored anonymous functions pointed at purged modules, LiveViews missed assigns added
after mount.

- `41bb443` edge command loop crashed on a hot-loaded client with old state.
- `a95d07e` SessionLive fills missing assigns after a hot reload.
- `d518b83`, `f941e42`, `5f0e4ba` callbacks become MFAs or external captures.
- 11-26: about 48 "make X state a struct with a migrating code_change" commits. `69d6931` (11-27)
  still had to fill fields added since.
- Gates that fixed it, but late: `cb73176` (state-shape gate, needs a `@vsn` bump), `938b514`
  (code_change migrates every previous state), `91fc467` (check against the running release),
  `17ffc00` (refuse changed struct shapes, watch after load, fall back to restart), `c9e26fd`
  (refuse a dirty checkout).
- Incidents: fixes "on main but not live" (`elixir-bug-status`), ipython errors from processes that
  predated the fix (`ipython-erroring-again`), a deploy whose root relaunch waited forever on an
  idle sub-agent (`deploy-restart-deferred`, polianka d883e0b).

**Lesson:** decide hot load vs restart by tool, never by hand (`scripts/hot-reload.sh` does it now).
Check that the running build has the fix before calling it done.

## 2. Duplicate, replayed and lost messages

Delivery crossed four layers (page pending bubble, hub queue, manager queue, jcode daemon), each
able to retry, with no agreed id or ack point. Each round fixed one shape.

- Bubbles: `5002cf2` (never match an older row by text), `fdb106c` (match by command id, not text
  in a 10 s window), then `265c0e3`, `f0f352f`, `c7c26ab`, `f685e42` for restored and slow-ack cases.
  At least 5 sessions over 4 days (`duplicate-bubbles-again`, `double-bubbles-again-2/-3`,
  `double-sends-again-4`).
- Inputs: `b2e0b06` (acked messages leave the replay list one by one), `9cfc86b` (settle accepted
  inputs), `46216ca` (steer acks never matched, so they were resent on every reattach), `8e5e0ed`
  (resend with a fresh wire id, because jcode drops `duplicate:true` silently), `697df46` (stale
  accepted inputs not resent), `a1dc686` (stream chunks carry byte offsets).
- Manager batches re-fixed three times: `fb9dd3c`, `2743fd1`, `3cbf26a`. `0b7bb6d` dropped a
  redelivery sweep, `609328a` handed batches to the queue again.
- What fixed it in the end: one command log (step 06: `command.created` / `command.result`) and the
  bubble status read from one projected row (step 07).

**Lesson:** write the delivery contract (id, ack points, idempotency) before the code, and test it
with injected reconnect, relaunch and reload. Fix the invariant, then delete per-shape patches.

## 3. Test flakiness

Fixed sleeps and 0.5-5 s `assert_receive` windows on a loaded host with an NFS checkout; shared
tmp dirs and the live node's env leaking into tests.

- `95b2e1a` 8 partitioned BEAMs exposed many at once. `ed511a7` condition waits in 14 files.
  `8ecc93e` tmp_dir on local disk. `af87db9` unique temp dirs. `45c499b` private /tmp per session.
  `99b9610` default receive budget 10 s.
- Deflake passes on 11-22 (`d314eb1`), 11-23 (`7e9b20b`), 11-25, 11-26 (9 commits in a row).
- The suite went from 6-7 failures to 0 (1840 tests, about 265 s, `78c4a34`).

**Lesson:** a red baseline hides regressions. Keep it at 0 and never fix a flake with a longer sleep.

## 4. One shared process doing slow work

Edge runtime, tool handler, broker, root and store did disk, git, NFS or report reads inside
`handle_call`. One slow call stalled everyone, or a 5 s timeout was read as "dead".

- `27f5847` turn start becomes a cast. `f4f69fb` runtime never blocks on a busy session.
  `239db30` broker grants in a task. `440a46c` tool work under the task supervisor. `51ac4b4`
  SessionTable writes per topic lane. `d46d16e` backup scans off `/health` (11-28, still recurring).
- About 15 "off the busy path" commits on 11-25 alone. Quadratic restore fixed in `95ba0ad`.
- Incidents: web sends waiting 2-3.5 min while the TUI took 1-2 s (`hub-message-stuck-idle`: 52 of
  93 commands got "runtime busy", fixed in `233063f`, `b53b857`, `2c20ca7`). Busy managers relaunched
  in a loop because a timeout meant "gone" (`connect-slow-fix`, `94f994b`).
- What fixed it in the end: the edge split per topic (step 10), tools per topic (step 05), ETS read
  model (step 11), direct event path (step 21).

**Lesson:** one rule, not one fix per singleton: no IO in `handle_call` of a shared process, and a
timeout means busy.

Worktree prune, found by its own dry run (2026-11-28): a branch-name merged check said a tree with a new commit was
landed, because the merged set was built when the branch sat at main and the check then compared HEAD with the tip, and
both had moved. The merged set now holds `{branch, tip}` pairs and a tree is landed only at a stored tip. Regression:
`test/worktrees/prune_test.exs` (dry run keeps the committed tree).

Worktree prune, found by its first apply (2026-11-28): `git worktree remove` deletes the git admin entry before the tree,
so a tree that fails midway loses its `.git` link and part of its files (8 of 8 trees were damaged; restored from the
branch tips). The prune now deletes in place (entries first, then the tree, then the admin entry) and never runs
`git worktree remove`, `--force` or a branch delete. A failure keeps the link so the next run retries. Regression:
`test/worktrees/prune_test.exs` (in-place apply keeps branches, an ignored file keeps its tree, a symlink target survives,
a read-only subdir keeps the link, recreate reattaches the kept branch).

## 5. Display-only bugs

The store was right and the page was wrong: lost LiveView patches, `<details>` closing on patch,
broken markup hiding later messages, notices rendered as Lili bubbles.

- `b4436b1` chat stuck on the previous session. `28e812c` menus stay open across patches.
  `1fbb919` a bare link in bold broke the page. `7e0ca15` action lines render as notices.
- Diagnosis time went to proving the store held one row. `673e637` added the `dup_beacon`
  detector, which reports duplicates seen in real browsers.

**Lesson:** triage display vs data first. Browser checks at phone and desktop widths catch these;
unit tests passed on the broken base.

## 6. Lint and gate churn

- `1712cb6`, `6fbc824`, `4a7cf59` (formatter not idempotent in one run), `627b6e6` (sobelow baseline
  broke on line shifts).

**Lesson:** run format and lint before commit, and use line-independent baselines.

## 7. Sandbox and access

- `5716872` create nested write paths before launch. `488b351` /proc and /dev/shm. `d6c3fea` provider
  logins no longer masked. `ddfbf48` skip unreadable `.git`. `d7c78ab` relative grants resolve against
  the session checkout. `31c8aed` topic grants never expire.
- Access was computed in 4+ places (TS accessrt, root access, web actions, broker, bwrap spec), and
  relaunch on an access change killed running work (16 cases, `de093c7`). Step 13 made one record.
- Incidents: a grant "lost" that was only deferred to turn end (12 min); a resume refused because
  the grant covered a blocklisted `var/`, and `hub_send` returned `resumed: true` before the async
  start failed.

**Lesson:** one effective access record, a real-session sandbox smoke test, and async starts that
report failure.

## 8. Daemon and session lifecycle

- `e4a87cc` ghost listeners. `c0ad698` stale daemon replaced after deploy. `8f77ead` no relaunch of a
  launching session. `8afb5c8` git wrappers left about 624 sleep/sh loops. `1778c73` daemon ensure
  never kills a live daemon. `6ff8845` adopt by `JCODE_HOME`, not a pid from another namespace.

**Lesson:** test relaunch and deploy end to end (kill the daemon mid-turn) and check that no child
processes or sockets remain.

## 9-11. Data shape, status mapping, persistence

- Data shape: `54dda1f` one nil-topic event blocked every outbox write. `5ff453a` done report crash on
  map items. `879a3b2` map-valued card fields. `9170408` nested health values on /status. Step 04
  made boundary structs strict.
- Status/actor: `9e537d6` starting coerced to idle. `170ef9c` agent messages relayed as Lili.
  `fe28bf2` manager wake batches as Lili. A catch-all swallowed `ev:error` so turns hung.
- Persistence: `4e61d5e` ETS heir. `7b0747c` generation counter for torn reads. `81f47ba` db failures
  return errors. `1f9f7c0` bare checkpoint ignored.

**Lesson:** parse at the boundary, map every upstream value explicitly with no catch-all, and run
fault injection on owners and disks.

## 12-14. Git, merges, release deps

- Git: `b51756d` GitLock with stale `index.lock` clearing (Lili removed it by hand 4 times).
  `5144804` serialized worktree registry. `75bba65` retry on stray `:epipe`. A land stopped
  halfway left 81 changed files in the main checkout (06:34Z, 11-27).
- Merges: `c8c21fd` router lines lost in a rebase. `de198f3` committed `.mixhome` archives (reverted
  `5bacee3`). Five same-day reverts of the watch batch on 11-23 (`5bacee3`, `ea83352`, `4974895`,
  `d39f748`, `7652452`).
- Release deps: `4b8a20e` Jason used in `lib/` but only present in dev/test; the release crashed
  Topic.Server 21 times. `c26ea7e` (11-28) the same miss again in visit history. `f667f8a` rpc node
  name. `eeeb772` Landlock helper built before release.

**Lesson:** boot the prod release in CI, keep lanes short-lived, and land by moving refs, not by
editing the shared checkout.

## Close that did not stick (F3, 12-03)

- One `polianka topic close` (polianka-leave, 15:51:40Z) was followed by ten session closes in 100 s, each
  with a new run dir. Chain: the TUI heartbeat `topic_attach` 3.6 s later re-attached the topic (A5), the
  manager watchdog relaunched the manager, and a pending `manager_close` restart fires without a lease
  (`restarts.ex:43`), which closes it again. The nine "closes" at 1 s spacing in the debug log were web
  settings popovers (`settings_chips.ex:59`), not topics.
- Every stop, pause and close now records its cause (`edge cause:` log line, `cause` in the event).
  Detail: `dev/sessions/architecture-build-b/b0-audit.md`.

## One role per BEAM (B9-B10, 12-04)

- The hub ran `core,edge` long after every session had moved to topic nodes: the edge half hosted nothing but
  kept the in-node link, the host link and the host node alive, about 3 900 lines with their own bug classes.
  B9 set the unit to `POLIANKA_ROLE=core` (back out: one drop-in, `docs/migration-window.md`), B10 deleted
  `EdgeLink.Local`, `Polianka.Host.*`, `bin/polianka-host` and the `local_edge`/`host_link`/`host_node` config.
- A config block guarded by the role mix hid a second setting: `remote_edges` was set inside the
  `local_edge` block, so going core-only would have silently refused `topic.create` from remote edges.

**Lesson:** when a role or path loses its last user, delete it in the same week, and read every block a
removed guard encloses.

## What slowed diagnosis most

1. No delivery logs: the journal had HTTP sends but no queue, inject or ack lines, so hops were
   rebuilt from code.
2. Display vs data not split first.
3. No live repro. The quick cases used playwright against a private copy of the data.
4. The running code was not the code on main.
5. Hot reload vs restart decided by hand.
6. Live data (core.db, slow.log, /health) unreachable from the sandbox, so numbers were estimates.
7. The first hypothesis posted as a finding, then retracted.
8. A fix per shape, not per invariant.
9. Silent failures: `resumed: true` before the start, failed effort sets, silent failover, timeouts
   mapped to nil.
10. "Pre-existing" failures hiding new ones.

See `docs/debugging.md` for the procedure that follows from these, and `docs/adding-features.md`
for the checklist.
