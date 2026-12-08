# Old model properties mapped onto recs.qnt (records and reconcilers)

Every property of the earlier models (hub-node-link-design link.qnt and ops.qnt, quint-models e2e, access, lifecycle, land, lease) is mapped to a property in `recs.qnt`. "Same" = same name and meaning. "Structural" = the new design has no path where it can fail (no separate check). "Dropped" = the new spec removes the feature on purpose.

| old model | old property | recs.qnt property | how |
|---|---|---|---|
| link | NoSilentDrop | DraftOnlyOnAccept, NotSentMeansNotSent | the draft clears only when the row is stored; "Not sent" means it was not stored |
| link | NoSilentDisplayDrop | DisplayNoHole, DisplayCurrent | the page is a cursor over the hub copy |
| link | AckedDurable | DraftOnlyOnAccept (+ HUB_DURABLE rule, fault hub_lose) | an accepted send is a stored row |
| link | ReplicaIsPrefix | CopyIsPrefix | same, until a copy loss is repaired |
| link | NoDuplicateEffect | OnceEach, OneMergeEach, OneRunEach, OneInstallEach | each once-only effect has a request record |
| link | DisplayNoHole | DisplayNoHole | same |
| link | NeverRefused | NeverRefused | same |
| link | NotSentMeansNotSent | NotSentMeansNotSent | same (fault: lost reply) |
| link | ReplicaConverges | CopyConverges | same |
| link | DisplayCurrent | DisplayCurrent | same, plus the busy dot |
| link | CmdsComplete | RequestsResolve, CfgConverges, GrantConverges | commands are wanted or request records |
| link | WritesResolved | RequestsResolve, LandsRecorded, TaskResolves | every request gets an outcome record |
| link | SendsDelivered | SendsDelivered | same |
| link | TuiOnce | AtMostOnceToModel, OnceEach | the TUI message is one row |
| link | TuiWorks | TuiWorks, TuiCurrent, TuiNoHole | TUI reads the topic store, works with the hub down |
| link | CardResolves | CardResolves | same |
| link | HubDownWitness | HubDownWitness | same witness |
| link | OfflineWorkNeverSyncs (witness of a bad design) | CopyConverges after hub_down / hub_restart faults | must hold in the new design |
| link | NoFullRecovery (witness of a bad design) | CopyConverges after the copy_loss fault | must hold in the new design |
| ops | NoSandboxReleaseOp | structural | a release is a wanted-release record; the machine agent installs it, no session runs it |
| ops | NoHandRuns | NoLiliForDeclared, LandsRecorded | declared work runs without a card |
| ops | NoBootRefusal | NoBootRefusal | same (requests are records, filed while the target boots) |
| ops | StaleCardNeverBlocks | StaleCardNeverBlocks | same (new: a card for a resolved request never stays open) |
| ops | NoUnauthorizedRun | NoUnauthorizedRun | same (mutation bug_manager_any) |
| ops | NoWrongModelTurn | NoWrongModelTurn | same |
| ops | NoLiliForDeclared | NoLiliForDeclared | same |
| ops | OneRunEach | OneRunEach | same (prune request) |
| ops | OpsResolve | RequestsResolve, PruneDone | same |
| ops | OneRelease | OneRelease, OneInstallEach | same |
| ops | ManagerSeesOutcome | ManagerSeesOutcome | wakes are records read by cursor |
| ops | PromptsRun | SendsDelivered, CfgConverges | the pending prompt runs once the config is applied |
| ops | CardViewCurrent | DisplayCurrent, StaleCardNeverBlocks | the card view is read from the hub copy |
| e2e | ExactlyOneBubble | NoDupRows, DisplayCurrent | |
| e2e | AtMostOnceToModel | AtMostOnceToModel | same |
| e2e | NeverLost | SendsDelivered, CopyConverges | |
| e2e | StatusTruthful | StatusTruthful | same |
| e2e | ViewSynced | TuiCurrent, DisplayCurrent | |
| e2e | DeliveredSynced | PageSaysDelivered | |
| e2e | StuckFree2 | all liveness properties after the drain | |
| access | EnfWithinGrant, GrantedOnlyAllowed | GrantWithinWanted, NoWriteOutsideGrant | the applied grant never exceeds the wanted grant |
| access | NoWriteOutsideGrant | NoWriteOutsideGrant | same |
| access | GrantAppliedByNextCall | GrantAppliedByNextCall | grant checked at each tool call |
| lifecycle | SingleDaemon | SingleDaemon, OneHome | one daemon, one home machine |
| lifecycle | NoKillMidTool | NoKillMidTool | same |
| lifecycle | ResumeNotLost | SessionRuns | |
| lifecycle | StopFinalizable | CloseStopsAll, ChildStopsFirst | ending is a state that always completes |
| land | NoLostLand | NoLostLand | same |
| land | OneLive | OneLive | same |
| land | EveryLandRecorded | LandsRecorded | |
| land | NoBranchRefusal | not modelled | a config check, as in the old model |
| lease | StartOnlyAttached | StartOnlyLeased | |
| lease | LapseKeepsWork | SessionRuns, GrantNoLapse | |
| lease | CloseStopsAll | CloseStopsAll | same |
| lease | LeaseNeedsTui | dropped | the new design runs sessions without a TUI attached |

New in recs.qnt (no old counterpart): NoFalseDone, WatchResolves (c11 watches), and since c15 DisplayCurrent and PageSaysDelivered also hold with the hub gone for the whole run (pages served by the topic's home, flag NODE_PAGES), CopyFromHome, OneHome, MovedRuns, ChildRuns, ChildStopsFirst, TaskResolves, ScheduleFires, PruneDone, CrashLoopBounded, QuarantineCleared, GrantNoLapse, OneInstallEach, OneMergeEach.

Faults (22, at most 2 per run): node_restart, agent_restart, relaunch, hub_restart, hub_down, flap, hint_drop, spawn_lost, copy_loss, catalog, lapse, pubsub, conflict, tui_restart, reader_crash, cache_loss (old lost table), drop, dup, hub_lose, task_kill, watch_broken (a hand check that errors), job_hang (scenario task_dies also hangs the watched job); plus scenarios bad_build, move, task_dies, close, hub_gone, lili_away, crash_points. Reorder is not a fault: pull replies are delivered in any order and the cursor check orders them. Not carried over: link.qnt's `cap` fault (a full send buffer), because in the new design there is no in-memory send buffer to fill.

Crash points (scenario `crash_points`). Random faults rarely land in the one step between an effect and its record, and outcomes mostly happen in the fault-free drain, so the first 500-sample sweep missed four broken designs (no request record first, no wake record, no copy check, parent stopped first). The new scenario crashes once at each half-done point in the drain: a message handed to the model before its turn record (node restart), an install or land step running (agent restart), a schedule fired or prune done before its record (node restart), an unread wake (reader crash), a hub copy with rows (one row lost). The drain also tries the parent's stop before the child's, so only the rule keeps the order. With that, each of the four is caught (AtMostOnceToModel, ManagerSeesOutcome, CopyConverges, ChildStopsFirst) and the proposed design stays clean. NoDupRows and DisplayNoHole on the hub copy now hold except while a copy loss is waiting for repair, like CopyIsPrefix.


Totals (2026-12-07 04:45Z): 31 safety and 23 liveness properties, 54 in all; each is owned by exactly one build lane in report.md c14 (A 9, B 2, C 5, D 13, E 10, F 5, G 6, H 2, J 2). NoSandboxReleaseOp stays structural and is a lane A test, not a model property.

Grant at call: the drain makes one more write call in a turn after its grant changed mid-turn, so turning off GRANT_AT_CALL is caught in every 500-sample cell (before, random calls rarely hit that window and the ablation passed silently).

## Test and monitor per recs.qnt property (spec c13 "Coverage map")

Branch verify-coverage. Monitor = the row in `lib/polianka/records/monitors.ex` (`@props` for safety, `@live` deadline rows for liveness); breach and card rows also name the lib site that calls `watch/1` or `breach/3`, without which the row reads "no data". Tests are relative to the repo root; a bare file name is in the same directory as the previous entry. Liveness monitors are deadline rows (late past `deadline_ms` or 30 min since last write) and never block a switch.

| property | type | test | monitor |
|---|---|---|---|
| CopyFromHome | safety | test/topic_link/copy_check_test.exs:66, test/topic_link/copy_checker_test.exs:189, :212 (counted after the heal) | lib/polianka/records/monitors.ex:50 |
| NoDupRows | safety | test/topic_link/copy_check_test.exs:164, copy_check_replay_test.exs:10 | lib/polianka/records/monitors.ex:52 |
| AtMostOnceToModel | safety | test/records/message_test.exs:66, test/records/monitors_flow_test.exs:63 | lib/polianka/records/monitors.ex:53 |
| NeverRefused | safety | test/records/message_test.exs:119, test/records/message_issues_test.exs:5 | lib/polianka/records/monitors.ex:54 (watched at composer.ex:49) |
| DraftOnlyOnAccept | safety | test/records/message_issues_test.exs:5, test/support/d1_monitors.ex:11 | lib/polianka/records/monitors.ex:55 (watched at composer.ex:49) |
| StatusTruthful | safety | test/records/message_test.exs:66, test/records/monitors_flow_test.exs:64 | lib/polianka/records/monitors.ex:56 |
| DisplayNoHole | safety | test/pages/pages_replay_test.exs:11, test/pages/pages_corpus_test.exs:9 | lib/polianka/records/monitors.ex:58 (watched at pages/reconciler.ex:54) |
| SingleDaemon | safety | test/polianka/machine/sandbox_test.exs:46, daemon_test.exs:22, property_test.exs:5 | lib/polianka/records/monitors.ex:60 |
| NoKillMidTool | safety | test/polianka/machine/sandbox_test.exs:118, daemon_test.exs:70, test/records/requests_test.exs:533 | lib/polianka/records/monitors.ex:61 (watched at requests/session_run.ex:70) |
| StartOnlyLeased | safety | test/polianka/machine/sandbox_test.exs:34, daemon_test.exs:13 | lib/polianka/records/monitors.ex:62 (watched at requests/session_run.ex:70) |
| NoWrongModelTurn | safety | test/records/settings_replay_test.exs:6, settings_property_test.exs:5 | lib/polianka/records/monitors.ex:66 (watched at records/settings.ex:391) |
| NoBootRefusal | safety | test/polianka/machine/release_test.exs:61 | lib/polianka/records/monitors.ex:65 |
| NoUnauthorizedRun | safety | test/records/monitors_test.exs (unit only) | lib/polianka/records/monitors.ex:67 |
| NoLiliForDeclared | safety | test/records/requests_test.exs:256 | lib/polianka/records/monitors.ex:68 (watched at requests/adhoc.ex:115) |
| OneInstallEach | safety | test/polianka/machine/release_test.exs:44, machine/replay_test.exs:46 | lib/polianka/records/monitors.ex:64 |
| OneMergeEach | safety | test/records/requests_test.exs:179 | lib/polianka/records/monitors.ex:69 |
| OneLive | safety | test/records/requests_test.exs:179 | lib/polianka/records/monitors.ex:70 |
| GrantWithinWanted | safety | test/records/grants/grant_records_test.exs:74, grant_replay_test.exs:18 | lib/polianka/records/monitors.ex:73 |
| GrantNoLapse | safety | test/records/grants/grant_records_test.exs:123 | lib/polianka/records/monitors.ex:74 (watched at broker/grants.ex:315) |
| CrashLoopBounded | safety | test/polianka/machine/sandbox_test.exs:62, daemon_test.exs:44 | lib/polianka/records/monitors.ex:63 |
| OnceEach | safety | test/records/monitors_replay_test.exs:57, message_issues_test.exs:98 | lib/polianka/records/monitors.ex:81 |
| CopyIsPrefix | safety | test/topic_link/copy_check_test.exs:149, copy_check_replay_test.exs:10 | lib/polianka/records/monitors.ex:51 |
| NotSentMeansNotSent | safety | test/records/message_test.exs:165 | lib/polianka/records/monitors.ex:57 |
| NoWriteOutsideGrant | safety | test/records/grants/grant_replay_test.exs:18 | lib/polianka/records/monitors.ex:75 (watched at broker/grants.ex:315) |
| GrantAppliedByNextCall | safety | test/records/grants/grant_records_test.exs:149 | lib/polianka/records/monitors.ex:76 (watched at broker/grants.ex:315) |
| ChildStopsFirst | safety | test/records/monitors_coverage_test.exs:110, test/records/requests_test.exs:413 | lib/polianka/records/monitors.ex:77 (watched at records/requests.ex:115) |
| OneHome | safety | test/records/topic_home_test.exs:85, topic_home_property_test.exs:192, topic_move_replay_test.exs:6 | lib/polianka/records/monitors.ex:79 |
| OneRunEach | safety | test/records/requests_test.exs:333 | lib/polianka/records/monitors.ex:71 |
| TuiNoHole | safety | test/records/message_issues_test.exs:167 (node part; the TUI view is the jcode session itself) | lib/polianka/records/monitors.ex:59 (watched at topic_node/cli_socket.ex:307) |
| StaleCardNeverBlocks | safety | test/records/requests_test.exs:273, :282 | lib/polianka/records/monitors.ex:78 (watched at requests/adhoc.ex:115) |
| NoFalseDone | safety | test/records/monitors_coverage_test.exs:64, test/watches/verdict_test.exs:14, reconciler_test.exs:247 | lib/polianka/records/monitors.ex:80 |
| CopyConverges | liveness | test/topic_link/copy_check_replay_test.exs:10 | lib/polianka/records/monitors.ex:90 |
| DisplayCurrent | liveness | test/pages/pages_replay_test.exs:47, pages_corpus_test.exs:40 | lib/polianka/records/monitors.ex:91 |
| SendsDelivered | liveness | test/records/message_test.exs:66 (moduledoc map), test/support/d1_monitors.ex:11 | lib/polianka/records/monitors.ex:92 |
| PageSaysDelivered | liveness | test/support/d1_monitors.ex:11 (D1 replay) | lib/polianka/records/monitors.ex:93 |
| CfgConverges | liveness | test/records/settings_replay_test.exs:95 | lib/polianka/records/monitors.ex:94 |
| OneRelease | liveness | test/polianka/machine/release_test.exs:101 | lib/polianka/records/monitors.ex:95 |
| GrantConverges | liveness | test/records/grants/grant_replay_test.exs:65 | lib/polianka/records/monitors.ex:96 |
| SessionRuns | liveness | test/records/requests_test.exs:426, :466, test/records/monitors_coverage_test.exs:90 | lib/polianka/records/monitors.ex:97 |
| LandsRecorded | liveness | test/records/requests_replay_test.exs:5 | lib/polianka/records/monitors.ex:98 |
| NoLostLand | liveness | test/records/requests_replay_test.exs:129 | lib/polianka/records/monitors.ex:99 |
| RequestsResolve | liveness | test/records/runner_test.exs:161, :169, test/records/monitors_coverage_test.exs:77 | lib/polianka/records/monitors.ex:100 |
| ManagerSeesOutcome | liveness | test/records/d2/quint_replay_test.exs:24 | lib/polianka/records/monitors.ex:101 |
| CardResolves | liveness | test/records/d2/quint_replay_test.exs:95, test/records/monitors_coverage_test.exs:77 | lib/polianka/records/monitors.ex:102 |
| TuiWorks | liveness | test/records/message_issues_test.exs:98 | lib/polianka/records/monitors.ex:103 |
| CloseStopsAll | liveness | test/records/topic_home_test.exs:300, requests_test.exs:413 | lib/polianka/records/monitors.ex:104 |
| QuarantineCleared | liveness | test/polianka/machine/sandbox_test.exs:96, daemon_test.exs:44 | lib/polianka/records/monitors.ex:105 |
| ChildRuns | liveness | test/records/requests_test.exs:301, :312, requests_gate_test.exs:58 | lib/polianka/records/monitors.ex:106 |
| TaskResolves | liveness | Rust only: jcode/crates/jcode-app-core/src/server/supervisor_link_tests.rs:1437, :1476 | lib/polianka/records/monitors.ex:107 |
| ScheduleFires | liveness | Rust only: supervisor_link_tests.rs:1169, :1607, ambient/runner_schedule_fire_tests.rs:44 | lib/polianka/records/monitors.ex:108 |
| PruneDone | liveness | test/records/requests_test.exs:333 | lib/polianka/records/monitors.ex:109 |
| MovedRuns | liveness | test/records/topic_home_property_test.exs:46, topic_home_test.exs:147, topic_move_replay_test.exs:105 | lib/polianka/records/monitors.ex:110 |
| TuiCurrent | liveness | test/records/message_issues_test.exs:167 (late TUI messages turn it nonzero, delivered ones zero) | lib/polianka/records/monitors.ex:112 |
| WatchResolves | liveness | test/watches/reconciler_test.exs:226, gates_test.exs:83 | lib/polianka/records/monitors.ex:111 |
