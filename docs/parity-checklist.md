# Parity checklist (Lili: implement every missing/partial item of both reviews, except spec drops)

> History: parity items from the TS port; only the import rows still apply. Budget: 9500 tokens.

Retired with the TS stack: the adopt, rollback, `/ws/ext` and `/ext/*` rows below stay as history. What remains is import only (docs/history/ts_free.md).

Sources: jcode/dev/sessions/elixir-host-parity/{parity,bugfix-parity,still-open}.md (host, @631eeef), jcode/dev/sessions/hub-parity-review/{parity,bugfixes,robustness}.md (hub).
State: open | done <sha> | dropped <reason> | verify (lane must first check whether a later commit already fixed it).

Lanes: host-tools (X, C, bug lane L5), host-access (G approvals/access/start cards), host-root (R, L4), host-session (J, L1-L3, robustness 11), host-pi (G50-G60 + pi bugs), hub-pages (pages/settings/topic head/API, robustness 9, 12), hub-session (session view/composer/cards/transcript/keyboard/PWA/realtime + hub bug fixes + robustness 6, 8, 14, 15).

Order: top 5 robustness (lanes p10-*) → blockers → visible → minor.

## Host features (parity.md)

| id | feature | status@review | impact | lane | state |
|---|---|---|---|---|---|
| C10 | obligations.declareWaiting (parent waits on child) | partial | blocker | host-tools | done 899fc9b |
| C24 | turn.ended payload (outcome, duration, tools_used, cost_delta, stopped_by, interrupted_by send_now, retried, a | partial | blocker | host-tools | done 4b7d70f |
| C33 | Auto report on settle / reportInterim (D65 waitingWhy) → session.reported | partial | blocker | host-tools | done 4b7d70f |
| C36 | onCommit/notifyDependents: sibling waiting_on messages | partial | blocker | host-tools | done 899fc9b |
| C40 | Host exit: interrupted.mid_turn, one launch retry, turn.error, setErrored, errored report | partial | blocker | host-tools | done 6b89409 4b7d70f |
| G17 | Network access card | partial | blocker | host-access | done 22ef18f+899fc9b |
| G19 | hub_access_request → Lili-only ask card | missing | blocker | host-access | done 899fc9b |
| G20 | Access request answer: allow / edit / deny texts to child + manager passive line | missing | blocker | host-access | done 645435c |
| G25 | Access set → restart at turn boundary with new bwrap profile | missing | blocker | host-access | done e2334e3 |
| G26 | cmdSet (Lili edits access, confirm_widen, manager fixed) | missing | blocker | host-access | done e65aa03 |
| G32 | Root Server handler hooks (access/actions/recovery/sandbox) | partial | blocker | host-access | done 8021991+645435c |
| G50 | pi host: hold prompts/delivers while compacting | missing | blocker | host-pi | done d8bbdc8 |
| J2 | Steer shown in hub transcript (user entry on injection) | partial | blocker | host-session | done 08d82c6 |
| J39 | Sandbox required for children (refuse none) | partial | blocker | host-session | done 8294839 (+glue config) |
| J5 | Persistent send queue + recovery after restart (dedupe vs history) | partial | blocker | host-session | done 6b89409 |
| R13 | recovery.briefing + polianka.recovery | missing | blocker | host-root | done (existing test/root/server_test.exs:190) |
| R19 | set_autonomy + autonomy.changed | missing | blocker | host-root | done (existing test/edge/runtime_test.exs:415) |
| R32 | hub_kill / hub_spec / hub_fix / hub_session / hub_suggest / hub_handoff / hub_access_request | partial | blocker | host-root | done (existing test/core/tool_handler/lifecycle_test.exs) |
| X2 | Hub tool routing: non-core hub tools | partial | blocker | host-tools | done 679d810 4fb331b (idea/thread/treevee/cycle/propose_skill: spec drop §4.2) |
| C16 | compaction_start / afterCompaction re-queue (polianka.continue) | missing | visible | host-tools | done 6b89409 |
| C18 | polianka_setting_applied (queued model/thinking switch, refusal notify) | missing | visible | host-tools | done 4b7d70f |
| C2 | Spawn mode/role defaults + "only build may spawn build" | partial | visible | host-tools | done 95f41e7 + glue edge access |
| C20 | subagents.hostRestarted (mark bg tasks gone) | done 91d027a | visible | host-tools | verified: subagent_reconcile live=[] on relaunch (test/session/status_emit_test.exs C20, projection/subagent_reconcile_test) |
| C21 | subagent.message | missing | visible | host-tools | done 3bd9a12 (Jobs reads swarm member sessions/<sid>.json + .journal.jsonl; from_parent = member's user text, to_parent = its swarm tool messages; bg tasks get none, as TS subagents.ts:402 emits only for kind agent; nested agents dropped: jcode lets only the root session spawn swarm members, so none exist) |
| C23 | Dialogs: ui_cancelled → ui.dialog_closed; stale dialogs closed on host exit | missing | visible | host-tools | done 67d76dd |
| C26 | Lili stop recorded (stopped_by), never auto-resumed | partial | visible | host-tools | done e2334e3 d22d2ed |
| C27 | Cost reconcile via get_session_stats + context usage | partial | visible | host-tools | done 4b7d70f |
| C28 | Reviewer sessions: results.onChildSettled | missing | visible | host-tools | done 32cc80f |
| C3 | Model resolution / `model_unavailable` refusal | missing | visible | host-tools | done e9448ca (+glue server.ex default_ctx models) |
| C30 | guard.audit post-turn audit (audit.auto) | partial | visible | host-tools | done 9626c34 |
| C32 | Watch nudge (polianka.watch_nudge) | missing | visible | host-tools | done 932a08f |
| C34 | report.json / report.snapshot | missing | visible | host-tools | done 899fc9b |
| C37 | status computation (working tool+elapsed, waiting_ask, on hold, stopped_by, completing) | done 91d027a | visible | host-tools | verified: Session.Server.emit_status via Tools.SessionStatus (test/session/status_emit_test.exs); live tool elapsed not ticked |
| C38 | session.status board fields (report_takeaway, last_post, waiting_on, cost, context, sandbox_state, autonomy) | partial | visible | host-tools | done 783bbd7 (autonomy_effective from runtime set_autonomy, sandbox_state from session put_status; core keeps cost/context). Note: edge_link/native.ex status mapping drops sandbox_state (not lane file) |
| C4 | Access spec parse + accessRt.propose at spawn | partial | visible | host-tools | done 95f41e7 |
| C41 | Start-failure card (Retry/Stop ask), retryStart, settleAfterFailedIdleStart, kickoffFromCard | missing | visible | host-tools | done a3a3020 (core hook bd67a9c; glue /tmp/starts-glue.diff) |
| C43 | complete_session now / after_turn (completing, finalizeComplete) | partial | visible | host-tools | done ac24db2 |
| C44 | Pause (session.paused) | missing | visible | host-tools | done e2334e3 |
| C46 | Reopen completed session (session.reopened) | partial | visible | host-tools | done 7d3684d (+glue runtime resume reason) |
| C51 | Handoff (session.handoff, ho.onSettled, preparing/switching) | done 8ca4bfc | visible | host-tools | done 8ca4bfc (test: test/edge/runtime_test.exs) |
| C52 | Session proposals (proposal.created / proposal_*) | partial | visible | host-tools | done a3a3020 |
| C53 | sandbox.changed | missing | visible | host-tools | done e2334e3 |
| C8 | session.spawned with sandbox field | partial | visible | host-tools | done 95f41e7 + glue edge access |
| C9 | Report seed at spawn (reports.seed) | missing | visible | host-tools | done 899fc9b |
| G11 | Audit patch saved to dev/guards + 10s throttle + polianka.audit suspects msg | partial | visible | host-access | done d6f9352 (+glue) |
| G12 | onAuditAnswer revert / move to worktree | partial | visible | host-access | done 8021991 |
| G15 | Irreversible gate: upload class | missing | visible | host-access | done 386f4c6 (defs.json enum glue in /tmp/review-glue.diff) |
| G2 | Gate card with option set once/similar(≤20/24h)/session/24h/topic | partial | visible | host-access | dropped: guard replaced by kernel sandbox + broker cards (Lili 05:37); once/topic24 options exist in broker |
| G21 | Start card on hub_spawn (access_pending; Start/Edit/Cancel) | missing | visible | host-access | done a3a3020 |
| G22 | startsWithoutCard / routine bounds (auto_approve_starts, routine_roots) | missing | visible | host-access | done a3a3020 |
| G27 | Web grant create/revoke/allow cmds | missing | visible | host-access | done e2334e3 |
| G28 | session.access_proposed / session.access_changed events | missing | visible | host-access | done 899fc9b+e2334e3 |
| G3 | Gate card destructive "loss" warning text | missing | visible | host-access | dropped: guard gate cards replaced by kernel sandbox (Lili 05:37) |
| G31 | Proposal start card (P2 Start/Edit/Cancel) | partial | visible | host-access | done bd67a9c (answers need /tmp/starts-glue.diff) |
| G4 | guard.decision hub event per decision | missing | visible | host-access | dropped: no guard decisions (kernel sandbox) |
| G40 | In-doubt intent triage | missing | visible | host-access | done 16b819b (+da076df Intents.Triage) |
| G43 | acceptFact / result.reviewed on review | missing | visible | host-access | done de675bb + fa8ac7c runtime review_result |
| G45 | Reviewer sessions (requestReview, onChildSettled) | missing | visible | host-access | done 32cc80f (+7fc2c25 Review.Reviewer) |
| G46 | Skill proposals propose/adopt/write/resolve | missing | visible | host-access | dropped: skills in §4.2 drop list (propose_skill, skill_*) |
| G47 | Claims (TUI take-over: stop host, pty in sandbox, resume) | missing | visible | host-access | dropped: TUI claims never used (L-7JGF-0060), §4.2 |
| G52 | pi host: clear_queue / send_now | missing | visible | host-pi | done d8bbdc8 |
| G53 | pi host: set_model / set_thinking_level / compact / stats / models | missing | visible | host-pi | done d8bbdc8 |
| G59 | pi-sync: jcode↔pi harness switch (export/import delta, model pref, cost) | done 2b60fd4 | visible | host-pi | done d8bbdc8 |
| G6 | onPreApproval (manager pre-approves a gate) | missing | visible | host-access | done 8021991 |
| J1 | Steer while busy → soft_interrupt | partial | visible | host-session | done 08d82c6 |
| J10 | Stop/abort ordered with sends (later msg held for next turn) | partial | visible | host-session | done 44746e9 |
| J13 | polianka_setting_applied (model/thinking confirmed or refused) | partial | visible | host-session | done (main, native.ex model_change) |
| J14 | Model/thinking switch dividers in transcript | missing | visible | host-session | done 08d82c6 |
| J16 | Thinking/reasoning deltas → transcript thinking | missing | visible | host-session | done 08d82c6 |
| J20 | Compaction entry + compaction_end | missing | visible | host-session | done 5ac532a |
| J22 | Context usage (tokens/window) in state | missing | visible | host-session | done 08d82c6 |
| J29 | deliver: root custom message (c_<msg_id> dedupe, triggerTurn false=no-reply, delivered ack) | done 7152ea9 | visible | host-session | done 7152ea9 (test: test/edge/runtime_test.exs) |
| J3 | Follow-up queue (wait for turn end, first starts next turn, rest steer) | partial | visible | host-session | done 44746e9 |
| J36 | Held/on-hold: refuse custom tools + gate while held | missing | visible | host-session | done 375007b (+glue runtime) |
| J57 | Root: pi topic import/export sync (seed, delta, export after settle 15s) | partial | visible | host-session | done b7b0e14 (root pi_sync opts on adopt; the adopt flow is retired, pi import now runs through `mix polianka.import_pi`) |
| J63 | Root: ui.notify → polianka.notice custom message | done 5c6526c | visible | host-session | done 5c6526c (test: test/root/server_test.exs) | Root.Server.notice: passive line, rides next manager message |
| J65 | Images in prompts/steers | missing | visible | host-session | done 959290b (+glue runtime) |
| J8 | Clear queue (cancel_soft_interrupts_by_id + drop follow-ups) | missing | visible | host-session | done 7bb9d67 |
| J9 | queue_update events (pending steering/followUp lists to hub) | missing | visible | host-session | done 08d82c6 |
| R11 | Stale release watch + topic.relaunched | partial | visible | host-root | done cff70ca |
| R15 | Compress/compact nudge (maybeCompact 150k) | done 967f8b9 | visible | host-root | dropped: jcode manages its own context (Lili 2026-11-23); Session.Server.maybe_compact is a no-op (test/session/compact_nudge_test.exs) |
| R16 | rpc compact / clear_queue / get_state / get_session_stats / get_available_models / get_messages | partial | visible | host-root | done (existing test/edge/runtime_test.exs:445) |
| R17 | control.applied pause / hold / pause_all | done 91d027a | visible | host-root | verified: edge/runtime pause/pause_all/hold emit control.applied (test/verify/runtime_rows_test.exs) |
| R2 | input.received marking for human input (presence credit, lili_note to named children) | done (lane-proot + 996d336 named-child note) | visible | host-root | done 996d336 |
| R20 | set_mode + mode.changed + polianka.mode | done 91d027a | visible | host-root | verified: set_mode sends [polianka.mode] note (runtime_rows_test) |
| R21 | Presence (presence/presence_ping cmds, presence.changed, Presence class) | done | visible | host-root | done ad58a6a: presence op in the edge runtime |
| R22 | Assumptions (assumption.made, polianka.assumption/override) | missing | visible | host-root | done 2b5c422 (late conversion; tool path + override already existed) |
| R27 | answer_ask human-only for access/action asks (D51/D71) | done | visible | host-root | done 1b24296 |
| R28 | UI dialogs (ui.dialog_opened/closed, ui_response, askResolvedNotice) | dropped | visible | host-root | dropped by spec (still-open.md) |
| R3 | input.delivered event | done (lane-proot) | visible | host-root | done (existing test/edge/runtime_test.exs:356) |
| R31 | delegate cmd (polianka.delegate) | missing | visible | host-root | done (existing test/edge/runtime_test.exs:471) |
| R38 | topic_settings op (llm_ranking, auto_approve_starts, auto_relaunch) | done (lane-proot) | visible | host-root | done (existing test/edge/runtime_test.exs:365) |
| R39 | relaunch_root cmd | missing | visible | host-root | done (existing test/edge/runtime_test.exs:511) |
| R41 | set_access / grant cmds | partial | visible | host-root | done (existing test/edge/runtime_test.exs:482) |
| R42 | edit_doc / doc_get + doc.edited + polianka.edit_note | done | visible | host-root | Root.EdgeCmds edit_doc/doc_get (edge_cmds_test); routed via runtime glue |
| R43 | dev autocommit + dev.committed | done | visible | host-root | Root.DevRepo (debounced commit of dev/ on turn.ended, native topics with dev/), Topic.Server records dev.committed; dev_repo_test |
| R44 | revert_commit / review_result / request_review / result_update cmds | done | visible | host-root | revert_commit in Root.EdgeCmds; request_review -> reviewer spawn + result.updated in Topic.Server (native_topic_test) |
| R46 | polianka.build_gate / worktree land notice | missing | visible | host-root | done 7dbb5d3, 5b90ca7 (spec re-edit: Files.on_spec_edited + on_agent_file_write; edit_doc re-binds; agent write/edit tool hook not yet wired on the edge); done adb0007 (Session.Server tool_done runs on_agent_file_write for write/edit/multiedit/apply_patch; test: test/polianka/session/spec_write_hook_test.exs) |
| R48 | guard.decision emission | dropped | visible | host-root | dropped: guard replaced by kernel sandbox (Lili 05:37) |
| R6 | Wake budget (6 per 14h) + polianka.wake delivery | done fa8ac7c | visible | host-root | done fa8ac7c (watch wakes count in root budget) |
| R8 | Ledger card in prompt | done (lane-proot + bf4b9b0 ledger lines fed) | visible | host-root | done bf4b9b0 |
| R9 | polianka.ledger_refresh / ledger_delta / session_delta | missing | visible | host-root | done e252568 (session_delta/ledger_delta notes prepended to the next prompt) |
| X12 | TUI-typed prompt → hub transcript | done 91d027a | visible | host-tools | verified: Server.foreign_users wired on get_history (test/session/foreign_prompt_test.exs) |
| X5 | contact_parent reason "done" → session.reported + report.json | partial | visible | host-tools | done 899fc9b |
| X7 | 26 protocol events never emitted by Elixir | partial | visible | host-tools | done 107d098 + events3 (guard.decision; presence.changed + command.expired via var/events3-glue.diff, test/events/presence_changed_test.exs; subagent.message already: test/jobs/transcript_test.exs:44; dropped §4.2: drift.* (G44 drift_flag), proposal.resolved + audit.auto (ledger supersede/treevee/handoff state machine not ported), blob.available (no TS emitter)) |
| X8 | Cost tracking + persistence | partial | visible | host-tools | done 4b7d70f (pricing parity unverified) |
| C12 | registerProcess (treevee process nodes) | done 288bbb4 | minor | host-tools | dropped (treevee process nodes, spec §4.2 drop list; register_process left unused) |
| C17 | agent_start → first_turn_at, run state, autoResume.started | done df8d357 | minor | host-tools | first_turn_at via Runtime.turn_started; resume resends the task card when no turn ran |
| C22 | extension_ui notify/setStatus → ui stream, ui_status | missing | minor | host-tools | done 67d76dd |
| C29 | studioRt.end turn record / changed-files chip | done b7c461e | minor | host-tools | Polianka.Studio.Turns (snapshot/refs/patch); done adb0007 (checkpoint at the first edit via the tool gate, studio_undo ported; test: test/edge/runtime_test.exs "C29: studio checkpoint at the first edit") |
| C31 | restartPending deferred host restart | done 04d577c | minor | host-tools | done 04d577c (test: test/edge/restart_pending_test.exs, test/root/server_test.exs) | restart_pending routes asks; :hold rides after_restart |
| C35 | noteCommit → reports commits block | done 350d92b | minor | host-tools | done 350d92b (test: test/core/tool_handler/reports_access_test.exs) | commit on tool end -> report commits block |
| C39 | refreshWork (s.work outstanding snapshot) | done 391435d | minor | host-tools | Jobs rows -> Runtime.work/3 -> registry "work" (SessionStatus.work) |
| C5 | Fork context (refused for jcode) | missing | minor | host-tools | done e9448ca |
| C50 | node.snapshot emission | partial | minor | host-tools | done cc41751 |
| G23 | Access within parent → auto start | missing | minor | host-access | done a3a3020 |
| G24 | autoAdd write entry (polianka auto_add) | partial | minor | host-access | done c686b55 (+glue) |
| G29 | onKill of access_pending card / withdraw | missing | minor | host-access | done 572e718 |
| G36 | restartHold / releaseHeld (hold restarts mid-turn) | different | minor | host-access | done (covered by the idle-only daemon swap) session/server.ex:84-90,557-574 |
| G39 | Auto intent classification (IntentLog) | missing | minor | host-access | dropped: guard intent classification (kernel sandbox) |
| G44 | Key inflation drift.flagged | missing | minor | host-access | dropped: drift_flag in spec §4.2 drop list |
| G51 | pi host: abort 5s quick return (unwinding) | missing | minor | host-pi | done d8bbdc8 |
| G56 | pi host: extension loading / dedupe / drop polianka pkg | partial | minor | host-pi | done d8bbdc8 |
| G57 | pi host: project trust, child cache retention, env | missing | minor | host-pi | done d8bbdc8 |
| G58 | pi host: fire throttle for UI events | missing | minor | host-pi | done d8bbdc8 |
| G60 | pi-import: seed jcode session from pi topic | done 2b60fd4 | minor | host-pi | done d8bbdc8 |
| G7 | Duplicate-intent detection (dupIntent) | missing | minor | host-access | dropped: guard intent dedupe (kernel sandbox) |
| J17 | text_replace handling | missing | minor | host-session | done 5ac532a |
| J23 | Session stats (get_session_stats) | missing | minor | host-session | done (main, edge/runtime rpc) |
| J24 | get_state rpc (model, thinking, streaming, queue count, daemon socket) | partial | minor | host-session | done 5ac532a |
| J38 | patch/apply_patch targets in gate plan | done f07042b | minor | host-session | done f07042b (test: test/guard/guard_golden_test.exs) | Guard.patch_targets: per-file write checks, no-path block |
| J43 | Daemon env (telemetry off, websearch, JCODE_SWARM_MODEL=inherit, inherit logins) | partial | minor | host-session | done de088fe |
| J45 | Capability check session_tool_gate | partial | minor | host-session | done c3c8902 (+glue config) |
| J46 | Initial model/thinking/name on spawn | partial | minor | host-session | done 6f9d18c |
| J47 | saveSessionWhenFree (mark saved, retry on busy) | missing | minor | host-session | done 799b61f |
| J55 | Startup phase timings | done 55ecd93 | minor | host-session | done 55ecd93 (test: test/root/server_test.exs) | Root.Server timings: root_started/state_loaded/manager_ready |
| J56 | Root: topic slug, hub.json create, topic.json identity | done 23f0ab1 | minor | host-session | done 23f0ab1 (the TS adopt test and module are retired; native topic create keeps the identity files) |
| J6 | cmd_id claim (idempotent sends) | partial | minor | host-session | done 44746e9 |
| J62 | Root: catalog reload on runtime_info push | done ea0e3b7 | minor | host-session | done ea0e3b7 (test: test/web/read_test.exs) |
| R25 | hub_ask validation (MAX_OPEN 6, MAX_QUESTIONS 8, AGENT_IRREVERSIBLE) | partial | minor | host-root | done ccdf821 |
| R29 | claim/release cmds + claim.changed | dropped | minor | host-root | dropped by spec |
| R40 | kill / complete / reopen / resume session | partial | minor | host-root | done ccdf821 |
| R45 | watch_ctl / intent_resolve cmds; polianka.watch_nudge | done | minor | host-root | watch_ctl in Root.EdgeCmds; intent_resolve records intent.completed (native_topic_test) |
| R47 | polianka.untriaged / polianka.trace | dropped | minor | host-root | dropped by spec |
| R49 | transcript_pull / subagent_pull / fetch_local | partial | minor | host-root | done 8ef4a6e (hub /n/:nid/sub/:sid issues subagent_pull on connect via PoliankaWeb.HostPull, shows the page, Pull more/again pages on with since; test: test/web/subagent_live_test.exs) |
| R50 | skill_* cmds | dropped | minor | host-root | dropped by spec |
| R53 | Sandbox capability | partial | minor | host-root | done e6aa368 |
| X10 | dev autocommit (dev.committed) | done df8d357 | minor | host-tools | Topic.Server.dev_trigger/1 |

## Host bug fixes (bugfix-parity.md)

| id | bug | status@review | impact | lane | state |
|---|---|---|---|---|---|
| B4 | Switching model on a busy session blocked the caller. Messages sent during a host restart were lost. A re-sent | partial | blocker | host-session | done 6b89409 |
| B5 | Messages lost or delivered twice across root restarts (no ok-duplicate replay, welcome replay, bind wait); err | partial | blocker | host-session | done 6b89409 |
| B6 | Passive context lost on restart; only running sessions resumed (not ones with watches/jobs/children/queued); s | partial | blocker | host-session | done 6b89409 |
| B24 | Stream frames could be lost or reordered, resync didn't replay the live turn, and stalled streams went unnotic | partial | visible | host-session | done f5c26cc |
| B25 | The manager could not withdraw a stale action card, and a newer ref left duplicate cards | partial | visible | host-session | done 4fb331b |
| B27 | Lili's Stop was undone: manager/recovery resumed the stopped session; queued messages gave no reason | partial | visible | host-session | done 44746e9 |
| B28 | Watch guard hard-stopped on infra failures and never cleared; no reset | partial | visible | host-session | done b7b0e14 |
| B29 | Topic left rootless when lock holder died; stale roots not relaunched | partial | visible | host-session | done d1d0e94 |
| B30 | Delegation not bounded to named sessions/paths | partial | visible | host-session | done e41a84c |
| B31 | Stale/rootless topics looked healthy, no Relaunch | partial | visible | host-root | done 10c6a43 |
| B32 | Transcript rows misordered / duplicated live frames | partial | visible | host-root | done ea15e07 |
| B33 | Non-blocking asks (handoff, recovery, retry, blocking:false) were invisible in Needs-you/counts/inbox | done 11f0411 | visible | host-tools | Decisions chip folds them under Open questions + quiet badge; inbox already fyi |
| B34 | Prompt/git/context files leaked above project root; cwd lost on access edit; dev/ always writable | done 11f0411 | visible | host-tools | pi child GIT_CEILING+loader bound; access cwd kept; dev/ overlay + jcode ceiling pre-existing |
| B38 | Manager conversation, model and cost were lost on a pi to jcode root switch (and back) | still present | visible | host-session | done 46c8e80 (Pi.Switch prepare/finish wired in root/server.ex and `mix polianka.import_pi`; model+cost carried, switch_test/sync_test) |
| B44 | The hub showed the requested model and effort, not jcode's real ones. Switches were invisible or silently drop | partial | visible | host-session | done (main, native.ex model_change) |
| B48 | Messages sent while pi compacted were dropped; refused prompt reported success | still present | visible | host-session | done 212ebe7 (held during compaction: controls_test; refused prompt now an error) |
| B50 | Proposal card stuck after failed Start; card cancel did not resolve; revising lock never expired | partial | visible | host-session | done bd67a9c (lock read needs /tmp/starts-glue.diff) |
| B63 | Restart stopgaps: dirty scans ran on finished sessions, hosts restarted repeatedly per deploy, bg tasks weren' | done 47171bc | minor | host-session | done 47171bc (test: test/actions_runner/actions_test.exs, test/actions_runner/restart_hold_test.exs, test/edge/runtime_test.exs) |
| B68 | Relaunched root died when its manager session was busy at start, and a deploy approved during the relaunch kil | done 47171bc | minor | host-session | done 47171bc (test: test/actions_runner/actions_test.exs, test/actions_runner/restart_hold_test.exs, test/edge/runtime_test.exs) |
| B77 | TUI ask/access dialogs stayed open after resolution elsewhere and late answer applied twice; plain-string opti | not applicable / partial | minor | host-tools | done 67d76dd |
| B83 | Host signal deaths were reported as anonymous exits, and hosts weren't detached (setsid), so a killed root too | partial | minor | host-session | done 212ebe7 (signal deaths named via host_exit; setsid not applicable: hub-owned hosts exit on stdin EOF by design, no orphans) |
| B84 | Under a jcode root, children stayed pi, a resumed jcode child opened in the wrong home after a harness switch, | done f6b71a4 | minor | host-session | done f6b71a4 (test: test/core/tool_handler/tool_handler_test.exs) |
| B85 | Recovery asked Lili about in-doubt effects; finished sessions got Retry/Stop cards after crash | partial | minor | host-session | done 16b819b |
| B86 | Rename lost on stale snapshot/hello; renamed topic lost dev/topics folder | partial | minor | host-session | done 46c8e80 (stale hello keeps rename and folder; on-disk dev/topics move is outside lane) |
| B87 | Tool result lost its call row when page window split the pair | partial | minor | host-root | done 6bf633b |
| B88 | write/edit args and tool-call args truncated too hard; edit diff lost | partial | minor | host-tools | done e9448ca (+glue server.ex @tool_in_cap) |
| B89 | Context usage was not shown | still present | minor | host-session | done 08d82c6 |

## Hub features (hub-parity-review/parity.md)

| # | area | feature | status | lane | state |
|---|---|---|---|---|---|
| 6 | Pages | report.json export | missing | hub-pages | done ed2d15b |
| 7 | Pages | Result page /r/{rid} | missing | hub-pages | done 382bacb |
| 14 | Pages | Global settings page /settings | missing | hub-pages | done 382bacb |
| 15 | Pages | Topic settings page /t/{tid}/settings | missing | hub-pages | done 382bacb |
| 16 | Pages | Cost page /t/{tid}/cost | missing | hub-pages | done ed2d15b |
| 17 | Pages | Build page /t/{tid}/build (worktrees, gates, suggestions, revert) | missing | hub-pages | done 949a8e3 (routes via /tmp/pagesa-glue.diff) |
| 18 | Pages | Grants page (allow/create/revoke) | missing | hub-pages | done 6d0d867 (revoke; create stays on cards) |
| 19 | Pages | Policies / access page | partial | hub-pages | done 949a8e3 (routes via /tmp/pagesa-glue.diff) |
| 20 | Pages | Audit page + undo | missing | hub-pages | done 949a8e3 (routes via /tmp/pagesa-glue.diff) |
| 21 | Pages | Compare page /compare | partial | hub-pages | done 1579020 (routes in /tmp/pagesb-glue.diff) |
| 22 | Pages | Metrics view | partial | hub-pages | done 1579020 (routes in /tmp/pagesb-glue.diff) |
| 23 | Pages | Docs view/edit | missing | hub-pages | done 1579020 (routes in /tmp/pagesb-glue.diff) |
| 24 | Pages | Evals page | missing | hub-pages | done 1579020 (routes in /tmp/pagesb-glue.diff) |
| 25 | Pages | Sandbox page | missing | hub-pages | done 949a8e3 (routes via /tmp/pagesa-glue.diff) |
| 27 | Pages | Archive list (archived topics/sessions, unarchive) | partial | hub-pages | done 382bacb (topics) |
| 28 | Pages | Subagents page | partial | hub-pages | done 6a8d335: /t/:tid/subagents SubagentsLive (test/web/pages_c_test.exs) |
| 29 | Pages | Tool output full view | done 2bd7c1d | hub-pages | done 8ef4a6e (?full=1 on an args_cut card issues transcript_pull{entry,full}, renders the stored/pulled uncut entry or says why; card links ?full=1; test: test/web/full_view_toolcall_test.exs) |
| 30 | Pages | Diff view /diff | partial | hub-pages | done 1579020 (routes in /tmp/pagesb-glue.diff) |
| 31 | Pages | Markdown blob view /md/{sha} | done 2bd7c1d | hub-pages | page with toc; ?vs diff via /diff/:sha |
| 33 | Pages | Offline page | missing | hub-pages | done 80d1a40 (main) |
| 34 | Pages | Admin ops /admin/* | partial | hub-pages | dropped global_hold on the §4.2 drop list; setup_code/set_password: users live in the TS hub.db, Polianka.Auth is read-only; rebuild: projections replay from the event log on topic start (6a8d335 covers the rest) |
| 37 | Pages | Mode sheet, ideas, cycles, prompts | missing | hub-pages | done 6a8d335 (prompts: /prompts, /prompts/:hash PromptsLive); dropped: mode sheet, ideas, cycles (codegen/drop.exs §4.2) |
| 49 | Topic head | Online/offline pill, host, model, cost | partial | hub-pages | done ed2d15b |
| 50 | Topic head | Stale release chip + Relaunch now | partial | hub-pages | done 5f2c1f2 |
| 53 | Topic head | Presence I am here / away / auto | missing | hub-pages | done 382bacb + glue runtime presence |
| 56 | Topic head | Digest (what happened while away) | missing | hub-pages | done 6a8d335: /t/:tid/digest DigestLive (digest.py port, per-user seen marker) |
| 57 | Topic settings | Auto relaunch toggle | missing | hub-pages | done 382bacb |
| 58 | Topic settings | Auto-approve routine starts toggle | missing | hub-pages | done 382bacb |
| 59 | Topic settings | Delegation settings | missing | hub-pages | done cbcbd1a (needs glue /tmp/hubui-glue.diff: Actions.set_delegation) |
| 60 | Topic settings | Per-topic session models | missing | hub-pages | done 382bacb + glue |
| 64 | Session view | Archived chip (session / topic) | partial | hub-session | done 7b4d247 |
| 68 | Session view | Delete session | missing | hub-session | done cc540bb |
| 69 | Session view | Archive all completed | missing | hub-session | done 7b4d247 |
| 72 | Session view | Context usage indicator | missing | hub-session | done ca393fe (pre-existing) |
| 74 | Transcript | Live streaming partial | partial | hub-session | done 6d2c335 |
| 82 | Transcript | Seen/unread markers | missing | hub-session | done ef75920 |
| 85 | Composer | Ctrl/Cmd+Enter to send | partial | hub-session | done 6d2c335 |
| 87 | Composer | Optimistic pending bubbles + Retry/Resend kept | partial | hub-session | done 6d2c335 |
| 90 | Composer | Command chips | missing | hub-session | done e163507 |
| 94 | Cards | Ask withdraw | missing | hub-session | done 7b4d247 |
| 98 | Cards | Grant ask cards (allow once/standing) | done 2bd7c1d | hub-session | revoke on grant line (7b4d247); Always allow row for grant_* options + allows/grant_ref (2bd7c1d); test 0e5d3e8 |
| 99 | Cards | Assumption keep/override | missing | hub-session | done 7b4d247 |
| 100 | Cards | Intent resolve | missing | hub-session | done 7b4d247 |
| 101 | Cards | Recovery latest/apply | missing | hub-session | done cc540bb |
| 102 | Cards | Guard reset | missing | hub-session | dropped: guard replaced by kernel sandbox |
| 103 | Cards | Command resend | missing | hub-session | done e163507 |
| 112 | Settings | Data saver auto/on/off | missing | hub-pages | done 51fec92 |
| 113 | Settings | Default session models per mode | missing | hub-pages | done 3fac742 |
| 114 | Settings | Workstations list, add token, revoke | missing | hub-pages | done 382bacb |
| 115 | Settings | Pair page approve/deny (/pair) | missing | hub-pages | done 56effb7 (main) |
| 116 | Settings | Account: password change, sessions, sign out everywhere | partial | hub-pages | done 3fac742 |
| 118 | Settings | About: db size, last backup | missing | hub-pages | done 382bacb |
| 120 | Keyboard | Session list nav ↑↓ j/k, Enter, ←, Home/End | missing | hub-session | done 7b4d247 |
| 121 | Keyboard | M reply, R report, ? help | missing | hub-session | done 7b4d247 |
| 124 | PWA | Manifest, installable, apple meta | missing | hub-session | done 7b4d247 (glue: layouts/router) |
| 125 | PWA | Service worker app-shell + page cache | missing | hub-session | done 7b4d247 (glue: router) |
| 126 | Notifications | Tab title / favicon badge for needs-you | partial | hub-session | done 7b4d247 |
| 130 | Realtime | Reconnect + replay without loss | partial | hub-session | done 6d2c335 (live text replay + pending restore) |
| 132 | Realtime | Multi-tab shared SSE | dropped: obsolete under LiveView (one socket per tab by design; upstream shared) | hub-session | n/a: one LiveView socket per tab by design; LiveText shares one upstream subscription per session (6d2c335) |
| 137 | API | /api tree/topics/nodes/feed/transcript/inbox/asks JSON | missing | hub-pages | done ed2d15b |
| 139 | API | /metrics (prometheus) | partial | hub-pages | done ed2d15b |
| 142 | API | Hosts add/delete HTTP | missing | hub-pages | done ed2d15b |

## Hub bug fixes (bugfixes.md)

| id | bug | status | lane | state |
|---|---|---|---|---|
| H2 | Ctrl+Enter after picking a model re-applied the model instead of sending | partial | hub-session | done 6d2c335 |
| H3 | Stream frames could be lost silently; no replay of the live turn on resync, no stalled-stream flag | partial | hub-session | done 6d2c335 |
| H19 | Underscores in words/paths (__init__.py, __dunders__) rendered as emphasis | partial | hub-session | done bdacb63 |
| H25 | Chevrons did not follow real fold state | partial | hub-session | done 7b4d247 |
| H27 | Re-rendered tool card lost Show all / Raw state | partial | hub-session | done 8ef4a6e (tool output Show all (N lines) + Raw toggle on markdown args, per-card choice in sessionStorage re-applied by Hooks.Fold updated(); test: test/web/full_view_toolcall_test.exs) |
| H29 | Live copy dropped before committed entry arrived (vanish/reappear) | still-present | hub-session | done 6d2c335 |
| H41 | Deleting newest topic broke rowid monotonicity, kept ingesting its frames | partial | hub-session | done bdacb63 + glue ext_socket 4006 |
| H42 | Malformed numbers gave 500 instead of 400 | partial | hub-session | done bdacb63 + glue components cap |
| H52 | Composer image thumbnail did not resolve (JPEG copy dropped) | partial | hub-session | done bdacb63 |
| H56 | Details did not close menu; any topic id relayed a post | done 2bd7c1d (to_topic only when true, tested; no Details menu item) | hub-session | glue tools.ex to_topic; no Details menu item (n/a) |

## Hub robustness (robustness.md)

| # | item | lane | state |
|---|---|---|---|
| 1 | Store wedge: all reads are serialized on the single writer GenServer (EXCLUSIVE lock, busy_timeout 0), so one  | p10-store | done d03086c (lane p10st) |
| 2 | An external sqlite client on core.db blocks the hub whenever it has to reacquire the lock (boot, failover, reo | p10-store | done d03086c (lane p10st) |
| 3 | Cold start takes 15 to 75 s. If the store is busy at boot, the checkpoint read times out and causes a full pro | p10-coldstart | done caa9ba4 (lane p10cs) |
| 4 | Hot reload invalidates closures held by live processes, causing BadFunctionError in LiveView hooks and Edge.Ru | p10-ops | done 17ffc00 (lane p10op) |
| 5 | Hot reload changes the assigns shape of LiveViews that are already running, causing KeyError crashes and a rem | p10-ops | done a95d07e |
| 6 | A mount can exit on a slow store: `Task.await(t, 5_000)` covers `Timeline.cards`, which makes about 7 sequenti | hub-session | done 6d2c335 |
| 7 | Bad release caused a crash loop | - | done (db7afaf boot check + restart rollback) |
| 8 | Text streaming re-sends the whole partial on every delta (O(n²) bytes), and every SessionLive in a topic recei | hub-session | done 6d2c335 |
| 9 | Plain HTTP on 0.0.0.0:8442 exposes the login form and session cookie to anyone on the LAN, with no brute-force | hub-pages | done 3fac742 + runtime.exs POLIANKA_BIND / POLIANKA_TLS_CERT+KEY (default unchanged 0.0.0.0) |
| 10 | Dist cookie and secret_key_base are readable from sandboxes (RCE into the hub) | - | done 50c9484 (lane-sec) |
| 11 | Session restart storm on a bad cwd | host-session | done 6b89409 |
| 12 | Static assets are served uncompressed with no max-age | hub-pages | done b5bb18f (main) |
| 13 | Stale git index.lock (L-7JGF-0092) | - | done f1e944f (git-lock) |
| 14 | Load-older grows the DOM without bound, and the client MutationObserver runs on every mutation | hub-session | done 7c2d186 |
| 15 | Multi-tab drafts are last-writer-wins | hub-session | done 6d2c335 |
