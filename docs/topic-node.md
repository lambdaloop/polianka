# Topic node (architecture B3)

A topic node is one BEAM per topic (`POLIANKA_ROLE=topic`, `POLIANKA_TOPIC_ID=<id>`). It owns the topic's events
(`topics/<id>/topic.db`), its runtime state (`runtime.db`), its sessions and a `cli.sock` for `bin/polianka`.
No distribution, no cookie, no web endpoint. Code: `lib/polianka/topic_node.ex` and `lib/polianka/topic_node/`.

| Part | Module | Job |
| --- | --- | --- |
| layout and checks | `TopicNode.Paths`, `TopicNode.Boot` | paths, local-disk check, schema refusal (exit 78), read-only smoke mode |
| tree | `TopicNode` | Tables, `Polianka.Topics`, topic start, Egress, `Polianka.Sessions`, `Edge.Runtime`, `CliSocket`, `Link` |
| cli.sock | `TopicNode.CliSocket` | verbs ping, status, attach, detach, close, stop, op |
| hub link | `TopicNode.Link`, `TopicLink.Proto`, `Link.Transport` | hello, welcome, events, ack, status, cmds, cmd_result |
| link queue | `TopicNode.Outbox` | non-event frames (`topic_register`, `cmd_result`) in `topic.db` meta rows |

## The hub link

`Link` starts only when `POLIANKA_HUB_URL` is set (config `:topic_node, hub_url`); a node without it runs alone.

* The outbox for events is the tail of `topic.db` past the meta row `hub_acked_seq`: nothing is copied. `ack`
  moves the row. A hub restored from a backup says `welcome acked_seq: N` lower than the node's count and the
  node sends the gap again (the hub's count wins).
* Other frames queue in the meta row `link_outbox` (a JSON list, oldest first, deduped by frame `id`) and replay
  in order after `welcome`. `topic_register` is queued first, so a topic created offline reaches the hub.
  No extra table: `schema_version` stays 1.
* `cmds` run on the node through `Runtime.handle/2`. Each is recorded as `command.created` and `command.result`
  (the shapes `Topic.Export.Commands` reads), answered with `cmd_result`, and remembered in `link_done` (500
  entries) so a repeat is answered from the memo and never applied twice. An expired command is answered
  `expired` and not applied.
* `nack proto` stops the link ("update: rerun pjcode"). `nack not_home` / `stale_owner` parks it until
  `Link.unpark/1`. Peers speak proto N or N-1 (`Proto.supported?/1`).
* Smoke mode (`mode: :smoke`) sends `hello` and nothing else: no register, no events, no commands, no writes.
* The Link owns no ask timers. Asks time out on the node's clock in `Root.Server.Sweeps`, connected or not.
  While `Owner.frozen?(topic)` (a migration window) the sweep skips the ask timers (`overdue`, `late_sweep`).

## Node.Boot: why `Edge.Runtime` boots with `boot: true`

The spec said "no Node.Boot". The node does start `Edge.Runtime` with `boot: true`, so `Edge.Node.Boot` runs. It
cannot start a session on its own:

* It is scoped by the node's own `runtime.db`, which holds the rows of this one topic. It starts one `TopicEdge`
  for that topic and nothing else.
* `TopicEdge.Boot.start/1` and `boot_children/1` start no root and no session unless `Lease.attached?`. Without
  a lease the topic edge sets `unattached_boot: true` and waits. Only a `topic_attach` (the cli.sock `attach`
  verb, from a TUI or `pjcode --headless`) runs the waiting boot. Pinned by `test/edge/lease_gaps_test.exs` and
  `test/topic_node/no_autostart_test.exs`.
* The topic runs with `strict_no_autostart` on (`Flags.put_local`): a dead daemon becomes `lost`, never relaunched.

Deferred to B3c: `Worktrees`, `BuildSlots` and `Broker` (they need the flock seams).

## Memory (gate C5)

An idle node measured 425 MB RSS with the default VM flags and 285 MB with two schedulers (`rel/env.sh.eex` sets
`ERL_ZFLAGS` for `POLIANKA_ROLE=topic`; `POLIANKA_NODE_ZFLAGS` replaces them). Gate C5 is 18 idle nodes under
300 MB RSS each and open under 5 s. About 93 MB of RSS is JIT code for the 2172 loaded modules and 180 MB is
anonymous heap; fewer loaded apps would lower it but is not planned.

## Hot reload

A topic node's release is pinned for its life: a hot load never reaches it. `Polianka.TopicNode.Link` and
`CliSocket` are listed in `docs/hot-load-audit.md`.
