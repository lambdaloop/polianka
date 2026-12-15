# Tool handler reads of `ctx.proj`

> Which tool reads of `ctx.proj` can name another topic and go through `Tools.Hub.Lookup`. Budget: 500 tokens.

Agent tool calls (`Polianka.Tools.Hub`) read the projection in `ctx.proj`. Since step 05 (19b0982d) tools always run per topic
(the global `Core.ToolHandler` and the `:tools_per_topic` flag are gone), and `ctx.proj` is the projection of the call's own topic (the `Topic.Server` state),
so every read that can name something of another topic goes through `Polianka.Tools.Hub.Lookup`
(local row first, then `Polianka.Core.Indexes` -> `Topic.row/4`).

## Cross-topic-capable reads (through Lookup)

| Read | Why it can cross topics |
|---|---|
| `Lookup.get(ctx, "sessions", id)` / `find_session` | `hub_send`, `hub_kill`, `hub_session`, `contact_parent`, descendant/ancestor walks take any session id |
| `Lookup.get(ctx, "results" / "asks" / "watches" / "intents" / "ledger_entries", id)` | ids come from the caller's arguments and may belong to a moved or child session in another topic |
| `swhere(ctx, table, sid)` scans (contact_parent results/posts/asks/intents by session) | the parent session may live in another topic |
| `Lookup.active_ledger/1` | duplicate check of `ledger_append` is global across topics (pinned by `cross_topic_pin_test.exs`) |
| `Lookup.rows_of_session/3` | rows of another session's topic |

## Topic-scoped reads (plain `ctx.proj`)

Everything filtered by `ctx.topic` or `&1["topic"] == ctx.topic`: `hub_list`, `hub_results`, `hub_watches`,
`ledger_query`, `hub_access` and proposals/asks scans by session of the same topic, topic settings,
`last_human`, `last_settled_at`.

Pins: `test/tools/hub/cross_topic_test.exs` (the global handler was deleted in step 05d, calls run per topic).
