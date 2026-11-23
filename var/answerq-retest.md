# answerq retest of fixed-live bugs

| id | retested how | result | test file |
|---|---|---|---|
| 1 | targeted tests pass; reverse-apply of 21bd113/5466278 did not apply cleanly, not mutated | PASS (64/64), not mutation-proven | test/edge/runtime_test.exs |
| 2 | tests pass; reverse did not apply | PASS (67/67; base run showed 1 flaky fail), not mutation-proven | test/edge/runtime_test.exs + foreign_prompt_test |
| 3 | mutation: revert 8db60ad topic/server.ex | PASS, fails without fix (10/11) | test/topic/native_topic_test.exs |
| 4 | mutation: revert 60966f7 runtime+tools | PASS, fails without fix (79/80) | runtime_test + turn_events |
| 5 | mutation: revert d6aaf9b grants.ex | PASS, fails without fix (35/36) | actions_test + host_wiring |
| 6 | manual mutation: drop "actor"=>"agent" in tools.ex:929 | PASS, fails without fix (5/6) | test/core/tool_handler/hub_send_test.exs |
| 7 | mutation: revert 390e6e7 transcript.ex | PASS, fails without fix (41/42) | edge_link + server_test |
| 9 | mutation: revert 69e4b98 | PASS, fails without fix (5/6) | busy_reattach test |
| 10 | manual mutation: conn.ex no skip_or_append | PASS, fails without fix (4/6) | test/jcode/conn_test.exs |
| 11 | mutation: revert 8e9fe6c ts_topic.ex | PASS, fails without fix (16/22) | busy_reasons + adopt tests |
| 12 | manual mutation: re-mask .jcode/.claude/.codex in sandbox.ex:338 | PASS, fails without fix (4/6) | test/sandbox/secrets_test.exs |
| 13 | tests pass with and without fix (no order assertion); JS part modal.js untested | PASS, NOT covered | test/web/controls_test.exs |
| 17 | mutation: revert fbc45ca | PASS, fails without fix (0/1) | ack test |
| 18 | mutation: revert 2bd7c1d components.ex | PASS, fails without fix (22/24 vs base 23/24, 1 preexisting fail) | session_live + full_view |
| 19 | tests pass (8/8); sidebar-only revert crashes app boot, not mutated | PASS, not mutation-proven | sidebar/event_store tests |
| 20 | new test renders rel/env.sh.eex, runs sh with foreign RELEASE_ROOT | PASS (1/1), not mutated | test/rel/env_sh_test.exs (new) |
