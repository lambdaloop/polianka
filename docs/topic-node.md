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

Set `POLIANKA_HUB_TOKEN` (config `hub_token`) to the hub's pairing token for this node's home; it goes in `hello`
and is never logged. `bin/polianka-node` passes `POLIANKA_HUB_URL` and `POLIANKA_HUB_TOKEN` to the node. `status`
frames carry `head_seq` so the hub can show how far its replica is behind.

## Hub side (architecture B4)

All behind the config key `topic_link_enabled` (default off: `/ws/topic` passes the connection through and the
`Polianka.TopicLink.Hub` process is not started).

* `PoliankaWeb.TopicSocket` (`/ws/topic`, after `EdgeSocket` in the endpoint) parses frames and pushes replies; every
  decision is in `TopicLink.Hub`. Checks on `hello`: proto N or N-1 (else `nack proto`, close 4003), the pairing
  token must belong to the hello's `home` (else 4002), then `Hub.register`. Close codes: 1001 hello or idle timeout,
  4000 bad frame, 4001 superseded, 4002 auth, 4003 proto, 4004 `not_home` or `stale_owner`.
* `Replica` applies `events` pages contiguously to the hub's store keeping the node's `seq`; the hub's position is
  the last seq it holds, and `ack` says it. Applied events are announced on the store's events channel
  (`EventStore.announce_stored/2`), so the hub's `Topic.Server` and the pages follow the node without the hub
  writing. A node event whose id the hub already holds in another topic (the node's `cmd-topic:c_...` echo of a
  web command, already in `_cmd:t:<topic>`) is not stored twice: ids are unique per store, so the copy has a hole
  at that seq, as before the migration. `Replica.first_divergence` skips holes. The hub's `copy_check` (in
  `new`; `shadow` only reports them) pulls other missing seqs from the node (`copy_ids` per block, `copy_rows`) and fills them through the hub
  (`Hub.fill/4` -> `Replica.fill/3`, idempotent by seq); a block whose only holes are such held ids is recorded as
  explained (its hub and node block hashes) and not compared again while both stay the same. `Catalog` keeps one owner row per topic (`live` by default,
  `topic_node` with `home` and `window_epoch` once migrated); `decide/3` is the rule for a hello (S3).
* `Transcribe` makes the hub's `transcript_entry` entities (the session page, search, attention and reports read
  them) from what `Replica` applied: the transcript step of `EdgeLink.Native.project`, which the hub's
  `Topic.Writer` ran before the migration. The node's own entities stay in its `topic.db`; protocol events are
  not made twice (the node appends them). `Transcribe.backfill(topic, from_seq)` re-projects the hub's copy
  (idempotent) after a gap, e.g. for events replicated by a release without it.
* `Inbox` queues commands for a topic node in the hub's store (the `_cmd` log shapes), sends the pending ones in
  `cmds` after `welcome`, records `cmd_result`, expires overdue ones, and pauses deadlines while a window is open.
* Deferred to B6: `blob_get`/`blob` and `catalog` delta frames (the frames exist in `Proto`; the hub answers none
  yet).

## One writer per topic, divergence and un-parking

A topic whose owner row is `topic_node` is written only by its node. On the hub, `EventStore.append/4` and
`append_with_entities/5` call `TopicLink.Forward.guard/4`: the events go to the node as an `append` frame (the
node answers `appended`), the hub copy gets them back through the replica, and a node that is down answers
`{:error, {:topic_node_down, text}}` instead of taking a local seq. Only `append_raw` (the replica, import,
segments) writes the hub copy directly. A node without the `append` cap gets a legacy local write and a loud log.

If the hub copy has a different event id at a seq than the node (the `{:seq_conflict, topic, seq, seq}` park of
2026-12-04), `Replica` returns `{:diverged, seq}` and `Hub.heal` re-welcomes the node with `resync: true`. The
hub events from that seq go to the hidden topic `_stray:<topic>` and come back to the node as `append` frames
plus one visible note (`kind: link_repaired`). Nothing is dropped and each id exists once. `/health`
(`topic_link`, warnings) and the topic page (`#link-note`) show a parked or repaired link.

A hub copy that is *ahead* of the node's head at `hello` (hub-side events the node never numbered) is healed at
once from `head_seq + 1`: those events move to `_stray:<topic>` and are re-appended by the node (append is idempotent
on the event id, so nothing doubles). A copy that differs *below* the node's head (the node resumed at a position
past the difference) is repaired by hand with `Hub.heal_from(topic, seq)` (rpc on the hub), seq = first differing
row, found by comparing ids of hub and node. A seq the hub has no row at is expected where the node's event id
already exists in another hub topic (the node's `cmd-<id>` `command.created` equals the original in `_cmd:<edge>`, a store
keeps one event per id): compare ignoring those seqs. Other missing seqs are filled by `copy_check` in `new`; to run it now
`CopyChecker.run_now(topic)` (rpc on the hub).

Un-park steps for a link parked by a node older than this fix: (1) deploy the hub (`scripts/restart.sh` when
`hot-reload.sh --check` asks for it), (2) stop the node's open sqlite handles of `topic.db` (a stray reader makes
the node retry "store locked") and start the node again on the new release (`pjcode` open, or
`bin/polianka-node start <id>`), (3) the hub heals on `hello` (ahead) or on the first conflicting `events` frame,
or by `Hub.heal_from/2`; check `/health` `topic_link` has no `refused`, `healed` shows the repair, and hub and node
`last_seq` are equal with the same ids.

## Live text and tool events

A session on a node publishes its in-flight text deltas and tool events on the node's PubSub, which no page
reads: the session page runs on the hub. `Events.LiveOut.relay/2` (called by `Session.Delta.flush/1` and
`Session.Server.Fanout.fanout/2`) hands them to the node's `TopicNode.Link`, which sends a `live` frame when the
hub's `welcome` said `"live" => true` (an older hub closes the link on unknown frames). `TopicSocket` broadcasts it
on `"node:<sid>"` as `{:stream, sid, ev}`, the shape the page already reads. Never stored, never acked, dropped
when the link is down, busy (500 queued) or the frame is over 64 KB: the stored `text_done` and tool rows are the
truth. Takes a hub deploy and a node restart (rerun pjcode).

## Attachments (blobs)

A figure a node session attaches (`hub_post`, `Tools.Attachments`) is kept in the node's own blob store
(`TopicNode.Link.put_blob/3`) and queued in the outbox as `blob_put` `blob:<sha256>`. The link sends it with the
bytes (base64, up to 11 MiB, the hub takes 16 MiB frames) when the `welcome` says `"blobs" => true`; the hub checks
the sha256, keeps it in its blob store and acks the id. A hub error leaves it queued for the next reconnect; bad data
or a blob over the limit is dropped with an error in the log. Before this the node tried the hub's `EventStore`
(not running there) and posted the figure without bytes ("hub blob store refused the bytes").

## Owner lookup and pjcode (architecture B5)

**One routing input on the hub: `Polianka.TopicLink.Owner`.** `lookup(topic)` answers `%{kind: :live | :topic_node,
link: :local | :up | :down, home, window_epoch, since, behind}` from the owner catalog row and the hub's link view;
`route(topic)` turns it into `{:live, core}`, `{:topic_node, hub}` or `{:error, text}`. A topic node that is down is an
error saying where the topic lives and since when ("topic T lives on HOME; its node is offline since ..."): there is no
fallback to another owner, and a catalog store that cannot be read raises instead of reading as `live` (R5, R6). With
the flag `topic_link_enabled` off every topic is `live` and nothing is read. `Commands.Native.command/4` and the
partition banner in `Topic.CommandLog.native_up?/2` use it. Edge-scoped doors (`EdgeLink.Hub`, `Commands.Edge`,
`edge_list`, `Topic.Idle`, broker, blobs, `_topic_create`) are about an edge machine, not a topic's owner, and are
listed as such in `test/topic_link/owner_contract_test.exs`, which fails when a new caller of the edge doors appears
that is in neither list.

**Moved topics (W11).** On the live node `polianka topic open|attach|close` refuses a topic the catalog gives to a
node: "topic moved to HOME, rerun pjcode (version 2)". `pjcode --version` prints the version, `polianka topic owner`
prints `topic_node<TAB>id<TAB>home` for such a topic.

**pjcode start-or-attach.** `bin/polianka` reads `$POLIANKA_TOPICS_DIR/index.json` (`{id: {slug, home, cwd}}`, written
by the migration, B6). When it names exactly one topic for this slug and folder, `topic open` runs
`bin/polianka-node open ID SLUG --pid $$ --cwd $PWD` (flock `node.lock`, start the node if `cli.sock` does not answer,
`attach` then the `open` verb, which runs `CLI.Open.run` in the node and answers the TUI argv), `topic attach` is the
presence heartbeat (`polianka-node heartbeat`, never starts a node) and `topic close` is `polianka-node leave` (never
starts a node). A topic on another machine stops with "topic lives on HOME: ssh there" (exit 3). Without the file, or
for any other topic, the live node answers as before, so the hub being down does not stop an open of a node topic.
The host-node route in `bin/polianka` is deleted (D7).

`topic list` does not show node topics yet.

## A new topic on a node (architecture B5b)

When the registry file exists and holds no topic for this slug and folder, `topic open NAME` asks the live node once
(`topic owner NAME`, 3 s). Only the answer `none` creates the topic on a node: `bin/polianka-node create NAME --pid $$
--cwd $PWD` takes `$POLIANKA_TOPICS_DIR/create.lock`, re-reads the registry, mints the id `<slug>-<6 hex>`, writes
`{slug, home, cwd}` into `index.json` (tmp file and rename), then runs the normal `open` path. The node's `OpenApi.create`
calls `Topic.create` with the launcher's id: it appends `topic.hello` and the manager's spawn, hands the spawn to the
node's own runtime and refuses when the node already holds a session of that topic. If the open fails before the topic
has a `topic.db`, the registry entry is removed again (and `index.json` with it when it was the only entry, which makes
the route inert). Any other answer from the live node, or none, takes the live path: no fallback to a node. The hub
learns the topic from the node's first hello: no owner row, no hub events and a normal hello make the node the owner
(`Catalog.reconcile/4`); a topic with hub history and no row stays live and a node hello for it gets `not_home`.
Not built: web creation, `topic list` of node topics.

**Node settings and the hub link (`node.env`).** `bin/polianka-migrate node-setup` writes `$POLIANKA_TOPICS_DIR/node.env`
(0600). `bin/polianka-node` reads it as data before it starts or smoke-boots a node: listed keys only
(`POLIANKA_HUB_URL`, `POLIANKA_HUB_TOKEN`, `POLIANKA_NODE_HOST`, `POLIANKA_JCODE_HOME`, `POLIANKA_JCODE_BIN`,
`POLIANKA_WORKTREES`, `POLIANKA_REPO`, `POLIANKA_EDGE`, `POLIANKA_PROMPTS_DIR`), never run as shell, a variable already
in the caller's environment wins. The node starts in its own folder (the worktrees default is relative to the working
directory) and `POLIANKA_NODE_HOST` is exported, so the hello's `home` is the same name the catalog and the registry use
(the full host name, not the short edge name). The hub side needs `topic_link_enabled`: the unit sets
`POLIANKA_TOPIC_LINK=1` and `node-setup` switches it on in a running node.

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

`scripts/hot-reload.sh` reaches the running topic nodes too, before it loads the hub: `scripts/node-hot-load.sh NEW`
asks every node that answers on its `cli.sock` (verb `hot_load`) to run the hub's own `scripts/hot_load.exs` for
the modules that differ between NEW and the release the node runs (`topics/<id>/release`). Same refusals as on
the hub (supervisors, a changed `@vsn`, old code still running); no post-load watch. A load that went through
pins NEW as well (`Holders.pin_release/3`): the marker names NEW, the boot release stays locked (its ERTS and
deps still run). A node that needs a restart (deps, runtime config, ERTS, a refused module, or a release without
the verb) is not loaded in place. `scripts/node-hot-load.sh` records it as pending in `topics/<id>/follow.json`
(from, to NEW, reasons, state, since) and starts `scripts/node-follow.sh <id>`, one detached follower per node.
The follower only acts on a node that is running: a node that is down is marked `node_down` and never started.
While no holder is attached it waits and says so (`waiting: no holder attached`). With a live session it waits up to
`POLIANKA_FOLLOW_GRACE` seconds (default 20) for the turn to finish (`waiting up to 20s for N live session(s) ...`), then
restarts the node mid-turn; an idle node is restarted at once. The restart stops the node, starts NEW with
`bin/polianka-node start` (`POLIANKA_RELEASE`), re-attaches the holders that are still alive, and checks that the node
runs NEW. Sessions are detached daemons and survive the stop; the node log says `idle:` or `mid-turn:` for each restart. If NEW
does not come up, the follower starts the old release, records `rolled_back`, and tries again: `POLIANKA_FOLLOW_RETRIES`
attempts in all (default 5), `POLIANKA_FOLLOW_RETRY_WAIT` s more after each failed one (default 60, then 120, 180 ...), and
then gives up with the reason kept (`gave up after N attempt(s)`). While it waits between attempts the state is `retrying`.
`stop_failed` is recorded when the node does not stop. A hot load that fails for any other reason is marked pending with
its error, and a hub restart (`scripts/restart.sh`) runs the same hot load for the nodes once the new release is healthy. The state is in `/health` under `topic_nodes` (node, pinned release, state,
reason) and in `topics/<id>/node.log`; `rolled_back`, `stop_failed`, `retrying` and `node_down` are health warnings.
`Polianka.TopicNode.Link` and `CliSocket` are listed in `docs/hot-load-audit.md`.
