# Phase 3: the hub in LiveView (lane contract)

Goal (plan Stage 3, spec §4.1, §10): the Python hub's pages, in §4.1 order, as Phoenix LiveView on :8452,
reading the Elixir core (imported hub.db data in `var/data`). Ranks 1-4 at parity first: playwright
screenshots side by side, :8442 (Python hub) vs :8452, reviewed by Lili. Then the rest.

Reference UI (read only): `../polianka/hub/src/polianka_hub/web/` (routes.py, views.py, templates/*.html,
static/*.css|js). Session page = `/n/{nid}` (templates/session.html, _session_live.html, _transcript.html,
_entry.html, _ask_card.html, _dialog_card.html, _composer_mode.html, _session_models.html, _session_menu.html,
_complete_dialog.html); topic page `/t/{tid}` (topic.html, _topic_head.html); home `/` (home.html,
_home_main.html); results/ledger/watches pages and their action partials.

## Rules (spec §10, §13a)

- LiveView streams for transcripts and feeds (bounded server memory: never keep a whole transcript in assigns).
- Composer draft kept in the browser (JS hook + localStorage keyed by node), survives a model switch and a
  reconnect. Send carries an idempotency key; a pending bubble shows until the event arrives.
- Visual toggles with `Phoenix.LiveView.JS`, no round trip.
- No node/npm build: serve `phoenix.js` and `phoenix_live_view.js` from the deps' `priv/static` with
  Plug.Static; our JS (hooks) and CSS live in `priv/static/` as plain files. CSS: port the hub's
  app.css/chrome.css etc., keep the look (it's a parity check).
- A request log line per HTTP request and per LiveView event (route, status, ms) via Logger metadata.
- Every page behind `PoliankaWeb.RequireLogin` (existing). LiveView `on_mount` checks the same session key.
- No blocking work in mount/handle_event beyond a Read call with a timeout (2 s); a slow read shows a
  placeholder, never a crash.
- Tests: `Phoenix.LiveViewTest` per page (render with fixture data, events produce the right Actions
  call). Keep them fast (<1 s per file).

## Interfaces (lane L3d writes these first; other lanes code against them)

```elixir
# lib/polianka_web/read.ex  (all return {:ok, value} | {:error, reason}; timeouts 2 s)
Read.topics()                       # [%{id, slug, title, attention, updated_at, archived}]
Read.topic(tid)                     # %{topic row, sessions: [session rows], manager: nid}
Read.node(nid)                      # session row (+ model, thinking, status, cost, mode, parent, topic)
Read.transcript(nid, opts)          # opts: before: cursor | nil, limit: 100 → %{entries: [entry], cursor}
Read.open_asks(nid) / Read.asks(tid)
Read.feed(tid, opts)                # posts + results, newest first, paged
Read.results(tid) / Read.ledger(tid) / Read.watches(tid) / Read.report(nid)
Read.models(nid)                    # picker list (cached catalog), current model/effort
# lib/polianka_web/actions.ex  (→ {:ok, command_id} | {:error, reason}; idempotent on idem key)
Actions.send(nid, text, mode: :send | :steer | :follow_up, idem: key)
Actions.abort(nid) ; Actions.answer_ask(ask_id, answer, idem: key)
Actions.set_model(nid, model, effort) ; Actions.complete(nid, opts)
Actions.adopt(suggestion_id) ; Actions.resume(nid) ; Actions.kill(nid) ; Actions.reopen(nid)
Actions.reject_result(rid, reason) ; Actions.confirm_ledger(eid) ; Actions.check_watch(wid)
# live updates: Phoenix.PubSub (Polianka.PubSub)
"topic:" <> tid   → {:events, [event]}           # every appended event, from Topic.Server
"node:" <> nid    → {:stream, %{kind, text, ...}} # live text deltas / tool progress
```

Actions map to the same command ops the Python hub sends today (wire.json ops: rpc, answer_ask,
complete_session, resume, ...); port the mapping from the Python handlers.

## Lanes (each worker: own MIX_BUILD_ROOT=_build_<lane>, MIX_ENV=test; never commit; no deps.get)

| Lane | Owns | Delivers |
|---|---|---|
| L3d data | `lib/polianka_web/read.ex`, `read/**`, `actions.ex`, `actions/**`, the PubSub broadcast in `lib/polianka/topic/**`, `test/web/read_test.exs`, `test/web/actions_test.exs` | Read + Actions + broadcasts, against Topic.Server/EventStore (start a Topic.Server on demand for imported topics); a fixture loader `test/support/web_fixtures.ex` other lanes use |
| L3a session | `lib/polianka_web/components/**` (layout, core components), `lib/polianka_web/live/session_live.ex` + `session_live/**`, `priv/static/**`, `lib/polianka_web/router.ex`, `lib/polianka_web/endpoint.ex` (Plug.Static, socket), `test/web/session_live_test.exs` | ranks 1-2: session page with transcript stream, composer (send/steer/follow-up/abort, draft hook, idem + pending bubble), ask cards; mounts L3b's components |
| L3b controls | `lib/polianka_web/live/controls/**`, `test/web/controls_test.exs` | ranks 3-6 as LiveComponents/function components: model+thinking picker (one control), complete dialog, adopt card, session menu with resume/kill/reopen |
| L3c pages | `lib/polianka_web/live/{home,topic,results,ledger,watches,report,studio,media}_live.ex` (+ subdirs), `test/web/pages_test.exs` | `/`, `/t/:tid`, results (Reject), ledger (confirm), watches (check now), spec viewer link, reports, studio, media, overview. Tell the lead (swarm message) the routes to add |

Lead: integration, router merges, deploy to :8452 with the imported data, playwright screenshots
(:8442 vs :8452) for Lili, phase review.
