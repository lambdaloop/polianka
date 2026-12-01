# Harness details

## Session subprocess environment

Clients can replace the current session's subprocess environment overrides using
`SetSessionEnv` (or the SDK's `setSessionEnv` / `set_session_env` helper). The map
replaces, rather than merges with, previous overrides. An empty map clears it.
Keys must be nonempty and contain neither `=` nor NUL, values cannot contain NUL,
and `JCODE_*` keys are reserved (case-insensitively).

These overrides apply to session-owned Bash subprocess launches, including queued
background launches. Each accepted job keeps its own snapshot. Updating or
clearing a session's map does not alter already accepted jobs or running
processes. Overrides do not mutate the daemon's process environment. They are
not a general override of provider authentication/configuration, shared MCP
servers, or unrelated daemon services.

Forks, transfers, and swarm children receive independent copies of their parent's
current overrides. Subsequent parent updates do not update existing children.
Clearing conversation history carries overrides to the replacement session ID.
Attaching an existing session uses that target's overrides, never the temporary
connecting session's map.
Session teardown removes the live registry entry, not environment copies already
held by running jobs. Independent sessions do not receive another session's map.

**Overrides are ephemeral and are explicitly lost on daemon restart or reload.**
They are not saved in session JSON, journals, reload recovery, or conversation
history. Loading a saved session does not restore them. Clients must reapply
overrides before submitting resumed work, including after reconnecting to a
restarted daemon. Automatic recovery may run without them: this feature adds no
fail-closed recovery barrier and must not be treated as one.

This is environment isolation, not a security sandbox or secret-redaction system.
The registry does not intentionally log or persist values, but a command can print
its environment into tool output, write it to disk, or transmit it elsewhere.
Subprocesses inherit ordinary daemon environment variables unless overridden,
and OS process inspection or another program running as the same user may expose
secrets. Only supply credentials to trusted commands and trusted child agents.

## Session tool HTTP proxies

`SetSessionEnv` also controls proxy routing for session-owned `webfetch` and all
local `websearch` engines: DuckDuckGo, Bing (HTML and API), SearXNG, custom HTTP
backends, and Kagi. This does not change API-key or endpoint resolution, which
still uses the existing tool configuration and daemon environment.

Recognized keys are `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY`, and `NO_PROXY`, plus
their lowercase aliases. Each exact key resolves from the session first, then
the daemon environment. Reqwest's uppercase-first alias precedence is applied
after that layering. Consequently a lowercase session alias does not override an
inherited uppercase alias. Scheme-specific proxies take precedence over
`ALL_PROXY`. Empty scheme-specific values fall back to `ALL_PROXY`, while an
empty uppercase alias still masks its lowercase alias. `NO_PROXY` retains
reqwest's host/domain/IP/CIDR/wildcard matching. Setting only `NO_PROXY` preserves
the inherited proxies for other hosts. As in the current reqwest system matcher,
CGI mode (`REQUEST_METHOD` present) disables proxy routing.

No proxy keys, or clearing the session map, restores the original daemon-client
behavior. Otherwise each tool invocation selects immutable effective proxy
settings before making requests. Updates affect only new invocations, not an
in-flight response, redirects, or a search invocation's fallback engines. The
existing user agents, connection/pool settings, fetch timeout overrides, and
custom/Kagi redirect and timeout policies are preserved. Invalid proxy settings
fail closed with a redacted error, never silently retry via daemon credentials.
Reqwest's existing redirect authentication behavior is unchanged: a cross-host
plain-HTTP redirect strips `Proxy-Authorization`, although it keeps the selected
proxy route. HTTPS CONNECT authentication and same-host redirects retain the
selected proxy credentials. Proxies requiring authentication on every redirected
plain-HTTP hop may reject that cross-host hop.

Clients share connection pools by effective proxy configuration and HTTP policy,
not session ID. The process-wide LRU holds at most 32 configurations/policies.
Replacement, inheritance, clearing, and session teardown remove cached clients
whose effective configuration is no longer referenced by any live session.
In-flight client clones survive eviction and cleanup. Proxy cache debug output
and transport errors do not expose proxy credentials or retain unsafe error
source chains. The ephemeral environment registry is still not a sandbox.

Provider/model requests (including provider-native web search) and daemon-internal
updates, usage, authentication refresh, and catalogs remain on daemon
configuration. OpenAI's raw WebSocket transport is unchanged and does not gain
HTTP proxy support here. Remote HTTP/SSE MCP clients also remain daemon-scoped.
Stdio MCP servers are shared/pool-scoped processes inheriting daemon environment,
not per-session overrides. Do not use session credentials to configure shared MCP
servers without a separate per-session transport/process isolation design.

## Session context ceilings

The harness API supports a persistent compaction ceiling for each session:

```json
{"v":1,"id":42,"req":"set_context_cap","session_id":"session-id","max_context_tokens":600000}
```

The reply reports both the normalized override and the effective budget:

```json
{"v":1,"reply_to":42,"ev":"context_cap_changed","session_id":"session-id","max_context_tokens":600000,"effective_budget":600000}
```

The effective budget is the smaller of the model's context window and the session
ceiling. If no session ceiling is set, `[compaction] max_context_tokens` supplies
the ceiling instead. A global value of `0` means the model window is uncapped.
A session override replaces the global ceiling, so it can raise or lower it, but
can never exceed the model window.

Pass `0` or `null` to clear an override and return to the current global default.
Overrides are isolated between sessions, saved with the session, and restored on
resume after a daemon restart. Older sessions without this field inherit the
global default. Model changes recalculate the budget without discarding the
override.

Changes requested during a running turn wait for the session lock without blocking
the connection's request reader. Lowering the ceiling does not interrupt the
active request or immediately rewrite the transcript. Existing compaction
thresholds apply to subsequent requests. Use `compact` to request compaction
explicitly. The ceiling is a compaction budget, not an exact outbound token limit.

Rust SDK: `client.set_context_cap(session_id, Some(600_000))`.
It returns the effective budget. Live `token_usage` events also carry an optional
`effective_budget` from the daemon, allowing clients to render a context meter
without treating the model's full window as the active compaction budget.

## Token optimization

`agentgrep` is jcode's grep tool, built for agents. Matches include file structure, such as functions and their locations, so an agent can understand the surrounding code without reading an entire file. Results are adaptively trimmed based on what the agent has already seen to reduce repeated context.

See the [agentgrep implementation](../crates/jcode-app-core/src/tool/agentgrep.rs).

## KV cache

Provider-side prompt caching lets repeated prompt prefixes reuse work from earlier requests. Jcode monitors provider-reported cache usage and compares request signatures to detect meaningful cache misses. The monitor runs inside the agent, so clients receive the same classified cache-miss events.

Cache reuse depends on the provider and the request. Monitoring makes misses visible rather than guaranteeing that every request will hit the cache.

See the [KV cache monitor](../crates/jcode-base/src/kv_cache_monitor.rs).

## Todo planning hierarchy

Define plans as **phases → lanes → items**, including plans with only one phase or lane:

```json
{
  "phases": [
    {
      "phase": 1,
      "lanes": [
        {
          "lane": "implementation",
          "items": [
            {
              "name": "Implement the change",
              "description": "Implement and validate the requested behavior",
              "status": "in_progress",
              "priority": "high",
              "confidence": "validated"
            }
          ]
        }
      ]
    }
  ]
}
```

Phases execute in declared order. Lanes within a phase can run in parallel, while items within a lane run in order. Items inherit phase and lane membership from their enclosing containers. Update existing items by `name` rather than resending the hierarchy. Names must be nonblank and globally unique across all phases and lanes. Use `description` for longer context and `rename_to` for an explicit rename, for example `{"update":[{"name":"Implement the change","rename_to":"Implement the feature"}]}`. Internal IDs are generated automatically and preserved when replacing a plan with the same task names. Legacy `id`/`content`/`details` calls remain accepted for compatibility. Flat saved todo lists remain compatible internally with storage, swarm coordination, and rendering.

A lane can optionally replace the default whole-prior-phase barrier with specific
prerequisite task names from strictly earlier phases. For example, add this phase
after the phase above:

```json
{"phase": 2, "lanes": [{"lane": "tests", "after": ["Implement the change"], "items": [
  {"name": "Test the change", "status": "pending", "priority": "high"}
]}]}
```

The tests lane can start as soon as `Implement the change` is successfully completed, even
if an unrelated lane in phase 1 is still running. Omit `after` to retain the
phase barrier. When present, `after` must contain unique, existing task names and
must not be empty. `remove`, `add.after`, and `update.lane_after` also reference
task names. Ambiguous names in legacy saved lists are rejected rather than
selecting an arbitrary task. Saved items
carry this setting as `lane_after`. Cancelled or deleted prerequisites do not
satisfy the dependency. The TUI shows concise `tests: after 1/1 · met`
progress and does not dim a prerequisite-ready lane merely because its phase is
later. This note describes the prerequisite gate, not the lane's lifecycle or
other blockers.

## Cancelling a todo

The active plan uses three statuses: `pending`, `in_progress`, and `completed`.
Cancel work you no longer intend to do with an action rather than another status:

```json
{"cancel":[{"name":"compiler-promotion","reason":"Superseded by publish-built-014"}]}
```

Cancellation removes the item from the plan and records why it was withdrawn.
It does not count as successful completion. If another lane explicitly depends
on that item, redirect its prerequisite to a replacement or explicitly clear
that dependency before cancelling (or in the same edit).

The cancellation history for a session lives at `todos/cancellations/<session-id>.json` under `JCODE_HOME`. It contains the item as it was before cancellation, the reason, and the timestamp.

When space is tight, the collapsed pinned todo view prioritizes rows with live workers before showing `+N more`. This is a display choice only. Expanding the list restores plan order, and scheduling and dependencies are unchanged.

## Pausing a todo

A todo has no "blocked" state. An unfinished todo keeps receiving automatic continuation unless one of these applies:

| Field | Level | Pauses until | Use for |
| --- | --- | --- | --- |
| `waiting_on: {ids, reason}` | todo | the listed background tasks or `await_members` waits finish | work that is already running somewhere else |
| `requires_user_auth: {reason}` | todo | the user authenticates and the field is cleared with `null` | a login, 2FA prompt, or credential the agent has no access to |
| `cannot_complete: "<reason>"` | goal | the reason is cleared with `""` | a goal that is genuinely impossible |

```json
{
  "update": [
    {"name": "Compare benchmark", "waiting_on": {"ids": ["bench-task"], "reason": "Rerun in progress"}},
    {"name": "Deploy to production", "requires_user_auth": {"reason": "Log in to the deploy dashboard"}}
  ],
  "goals": [
    {"group": "migration", "cannot_complete": "Source data was deleted upstream", "closed_feedback_loop": "absent", "feedback_loop": "None possible", "feedback_loop_relevance": "indirect", "feedback_loop_coverage": "narrow", "feedback_loop_traceability": "unmapped"}
  ]
}
```

These are conditions on unfinished work, not lifecycle statuses: keep the todo pending or in progress. A failed command, a retry, an approval, or a decision is not a reason to pause: `requires_user_auth` is only for authentication the agent cannot perform itself. `waiting_on` also accepts a bare list of IDs. Both todo pauses clear automatically when the todo is completed or cancelled.

The TUI shows the waiting reason on the todo row, marks a required login with **✋ Needs your login**, and lists a goal that cannot complete in the footer above the composer. Independent work stays actionable in every case.

The former `external_blocker` and `completely_blocked` item fields were removed. Saved todos that still carry them load as ordinary actionable todos, and a tool call that sends them is rejected with a pointer to the fields above.

## Live worker status in todo lanes

An assigned worker's todo lane shares the opened session's live status renderer: activity spinner, observed input/output tokens, streaming throughput, connection, elapsed time, and current tool intent. Missing metrics are not guessed from context size or lifetime totals. Waiting and stopped workers show their available reason instead of a live spinner. A todo that needs the user to log in pauses only itself, without hiding independent work in the same lane.

Passive worker status is displayed with the todo lanes rather than in a second list beside the pinned todo band. Focused worker navigation and transcript controls remain available.

## Hill-climbable measurements

A hill-climbable task has a concrete objective and a repeatable way to measure progress. Instead of stopping at an assertion that the work is done, an agent can make a change, measure the result, and iterate against that feedback.

Jcode's todo assessments record the feedback loop, its coverage, how directly it tests the requested outcome, and the evidence for stopping. This distinguishes an implementation change from a validated user workflow.

See the [todo tool implementation](../crates/jcode-app-core/src/tool/todo.rs).

# Harness API v2 capabilities (minor 12)

Negotiated in `hello` via `caps_wanted: [..]`. `hello_ok` echoes `api_minor` and
`granted`. Without `caps_wanted` the connection is byte-identical to v1.
Caps the bridge does not support are not granted (silently dropped).

## ready
| Item | Value |
|---|---|
| Request | `caps_wanted: ["ready"]` |
| Event | `ready{daemon_epoch, sessions, version}` right after `hello_ok` |
| Notes | `sessions` is currently empty. `ping`/`pong` unchanged. |

## lifetime
| Item | Value |
|---|---|
| Request | `lifetime:{on_disconnect: continue\|cancel\|crash}` |
| Effect | Explicit value wins over the client-name rules (iOS/android continue, desktop crash) |

## idempotent_create
| Item | Value |
|---|---|
| Request | `create_session{idempotency_key}` |
| Effect | Same key within 24h re-attaches the original session; persisted in `$JCODE_HOME/sdk-idempotency.json` |

## msg_ids
| Item | Value |
|---|---|
| Request | `send_message`/`soft_interrupt` with `client_msg_id` |
| Events | `message_accepted{client_msg_id, disposition turn\|steer\|follow_up, duplicate?}` then exactly one of `message_injected{client_msg_id}` / `message_discarded{client_msg_id, reason cancelled\|cleared\|session_closed}` |
| Dedupe | 1000 ids / 24h per session, persisted in `$JCODE_HOME/sdk-msg-ids.json`; a repeat is answered `duplicate:true` and not re-sent |
| Restart | Ids left open by a previous bridge process are discarded `session_closed` once on re-attach |

## tool_timeouts
| Item | Value |
|---|---|
| Needs | daemon cap `harness_v2_tools` (otherwise not granted) |
| Request | `configure_tools.tools.custom[i].timeout_ms` (default 120000, max 3600000; out of range or without the cap is `invalid_request`) |
| Heartbeat | `tool_progress{session_id, call_id, note?}` restarts that call's idle timer; replied `ok` |
| Limits | No progress for `timeout_ms` times out the call. The max applies from call start even with progress. |

## call_ids_v2
| Item | Value |
|---|---|
| Needs | daemon cap `harness_v2_tools` |
| Ids | Callback ids become `sdk-<daemon epoch base36 ms>-<n>` |
| Ack | `tool_result` is followed by `tool_result_ack{call_id}` after the daemon accepts it |
| Stale | A result carrying another daemon epoch is refused with `stale_call` |

## event_seq
| Item | Value |
|---|---|
| Frames | Streamed (non-reply) frames carry `seq`, monotonic per session and persisted in `$JCODE_HOME/sdk-event-seq.json` (reserved in blocks of 1000) |
| Resume | `attach_session{resume_after}` replays missed frames from a ring of 2000 per session |
| Gap | If the ring no longer covers the gap (or the bridge restarted) the bridge sends `resync_required{session_id, latest_seq}`: refetch state, then continue from `latest_seq` |

## wake_ack
| Item | Value |
|---|---|
| Needs | daemon cap `host_wake_owner` |
| Request | `timeouts:{wake_ack_ms}` in hello (default 30000) |
| Events | `wake_requested` gains `wake_id`; the host answers `wake_ack{wake_id}` (replied `ok`) |
| Fallback | No ack in time: the bridge sends `wake_fallback{session_id, wake_id}` and delivers the wake notification to the session itself. A late ack is a no-op. |
| TUI-only | A session with no host owner is woken internally at once, as before |

## SDK client API (Rust)

The `jcode-sdk` client speaks every cap above. Nothing changes unless you ask: a default `ConnectOptions` sends a v1 `hello` with no v2 keys.

```rust
use jcode_sdk::{ConnectOptions, CreateSessionOptions, JcodeClient, V2Options};
use std::time::Duration;

let client = JcodeClient::connect(ConnectOptions {
    v2: V2Options::all(), // or V2Options::with_caps(["msg_ids", "event_seq"])
    ..Default::default()
})?;
if client.has_cap("msg_ids") { /* the bridge granted it */ }
```

`V2Options` also carries `on_disconnect` (cap `lifetime`) and `wake_ack_timeout` (cap `wake_ack`, sent as `timeouts.wake_ack_ms`). Some caps need a daemon capability, so always check `has_cap` rather than assuming a request was granted. A method whose cap was not granted fails locally with `ErrorKind::InvalidOption` and sends nothing.

| Cap | SDK surface |
|---|---|
| `ready` | `connect` waits for the `ready` event (bounded by the request timeout, so a broken bridge fails instead of hanging). `client.ready()` returns `ReadyInfo{daemon_epoch, sessions, version}`. |
| `lifetime` | `V2Options.on_disconnect` |
| `idempotent_create` | `CreateSessionOptions.idempotency_key` |
| `msg_ids` | `send_message_with_id(session, client_msg_id, content, images, reminder, wait_for_accept)` returns a `PendingMessage`. `ack` holds `MessageAck{disposition, duplicate}` when the accept was awaited, and `wait_outcome(timeout)` returns `MessageOutcome::Injected{turn_id}` or `Discarded{reason}`. A duplicate has no outcome of its own. To steer a running turn use `soft_interrupt_with_id`, whose `client_id` is the message id and reports disposition `steer`. |
| `tool_timeouts` | `tool_progress(session, call_id, note)`, and `timeout_ms` on custom tool definitions |
| `call_ids_v2` | Transparent. `submit_tool_result` is unchanged. A stale call comes back as a harness error with code `stale_call`, and `tool_result_ack` arrives as an event. |
| `wake_ack` | `wake_ack(wake_id)` for each `ApiEvent::WakeRequested`. Without it the bridge sends `WakeFallback`. |
| `event_seq` | `last_event_seq(session)` is the highest `seq` seen. After a reconnect call `events(Some(session))` first, then `attach_session_resume(session, last_seq)`. A `ResyncRequired` event means refetch with `get_history` and continue from its `latest_seq`, which the client records as the new mark. |

`sdk_tests/parity.rs` fails if the SDK gains a public method that is not in its capability list.

For clients that read frames themselves, `jcode_harness_api::read_frame_with_seq` returns the frame and its `seq`, and `read_frame` ignores `seq`. The cap names are constants in `jcode_harness_api::caps`.

## Supervisor contract (host hooks)

jcode names no host. A supervisor (a launcher or manager that embeds jcode) integrates through generic hooks:

- `JCODE_EXTERNAL_SERVER=1`: the supervisor owns the server. The TUI never spawns a replacement and only reconnects to the existing socket.
- `server.wake_mode = "external"`: the daemon emits wake requests and leaves turn scheduling to the supervisor.
- `JCODE_SESSION_LABEL`: a short human label shown at the right of the TUI status line.
- `[[extensions]]` in `config.toml`: host slash commands.

```toml
[[extensions]]
command = "topic"            # slash name
help = "Open a topic manager"
exec = "pjcode"              # PATH lookup or absolute
list = ["topics", "--json"]  # optional: prints [{"name","label","detail","cwd"}] for the picker
open = ["{name}"]            # argv appended for a chosen or typed row
env = { }                    # extra environment
```

The picker runs `exec list...` with a 2 s timeout in the session working directory and falls back to a "Type a name" row on any failure. Every extension gets `JCODE_BIN=<current jcode executable>`, and its stderr goes to `~/.jcode/logs/ext-<command>.log`. If `pjcode` is on PATH and no entry defines `topic`, a built-in `/topic` extension is active.

`display.legacy_notice_prefix` (default `true`) keeps recognizing host notices written before notices were typed. It is planned to default off after one release.
