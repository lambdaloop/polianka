defmodule Polianka.Projection do
  @moduledoc """
  Pure in-memory port of the Python hub's reducers (polianka_hub/reduce + inbox + ledger, watches, studio, build,
  proposals, reports, signals, subagents). `new/0` -> state, `apply/2` folds one event (string-keyed map, see below),
  `rows/2` returns a derived table's rows (rollups and topic_ingest are computed on read, like the hub's rebuild).

  Event keys: id, topic, seq, node, gen, ts, received_at, type, class, takeaway, origin, v, payload (and optionally
  rowid). The payload is upcast with `Polianka.Protocol.Upcast.upcast/3`. Dropped event types are ignored. A reducer
  that raises leaves the state untouched (the hub rolls the event's transaction back).
  """
  alias Polianka.Projection.Commands

  alias Polianka.Projection.{
    Db,
    BrokerAudit,
    Cards,
    Core,
    Core2,
    Ledger,
    MessageStatus,
    Proposals,
    Watches,
    StudioBuild,
    Reports,
    Signals,
    Subagents
  }

  alias Polianka.Projection.{Schema, Store}
  alias Polianka.Protocol.{Upcast, Generated}
  alias Polianka.Topic.Tables

  @rank %{
    "needs_you" => 8,
    "errored" => 7,
    "working" => 6,
    "waiting_watch" => 5,
    "claimed" => 4,
    "idle" => 3,
    "paused" => 2,
    "stopped" => 1,
    "complete" => 0
  }

  @reducers %{
    "topic.hello" => [{Core, :topic_hello}],
    "topic.offline" => [{Core, :topic_offline}],
    "replay_gap" => [{Core, :replay_gap}],
    "node.snapshot" => [{Core, :node_snapshot}],
    "session.spawned" => [{Core, :session_spawned}],
    "session.status" => [{Core, :session_status}],
    "session.paused" => [{Core, :lifecycle}],
    "session.resumed" => [{Core, :lifecycle}],
    "session.stopped" => [{Core, :lifecycle}],
    "session.completed" => [{Core, :completed}],
    "session.reopened" => [{Core, :reopened}],
    "session.archived" => [{Core, :session_archived}],
    "session.unarchived" => [{Core, :session_archived}],
    "session.deleted" => [{__MODULE__, :session_deleted}],
    "session.reported" => [{Core, :reported}, {Signals, :after_session_reported}],
    "turn.ended" => [{Core, :turn_ended}, {Proposals, :after_turn_ended}, {Signals, :after_turn_ended}],
    "turn.started" => [{Signals, :note_turn_started}, {MessageStatus, :turn_started}],
    "turn.error" => [{Core, :turn_error}],
    "input.received" => [{Core, :input_received}, {Commands, :input_received}, {MessageStatus, :input_received}],
    "input.delivered" => [{Commands, :input_delivered}, {MessageStatus, :input_delivered}],
    "command.created" => [{Commands, :command_created}, {MessageStatus, :command_created}],
    "command.result" => [{Commands, :command_result}, {MessageStatus, :command_result}],
    "command.expired" => [{MessageStatus, :command_expired}],
    "card.brief_set" => [{Cards, :brief_set}],
    "card.approach_set" => [{Cards, :approach_set}],
    "card.approach_switched" => [{Cards, :approach_switched}],
    "card.picture_set" => [{Cards, :picture_set}],
    "card.choice_added" => [{Cards, :choice_added}],
    "card.choice_picked" => [{Cards, :choice_picked}],
    "claim.picked" => [{Cards, :claim_picked}],
    "card.related_set" => [{Cards, :related_set}],
    "presence.changed" => [{Core, :presence_changed}],
    "post.created" => [{Core, :post_created}, {StudioBuild, :after_post_created}],
    "result.created" => [{Core, :result_created}],
    "ask.created" => [{Core2, :ask_created}],
    "ask.answered" => [{Core2, :ask_answered}, {Proposals, :ask_answered}],
    "ask.cancelled" => [{Core2, :ask_cancelled}],
    "approval.delegated" => [{Core2, :ask_delegated}, {BrokerAudit, :delegated}],
    "broker.ran" => [{BrokerAudit, :broker_ran}],
    "ui.dialog_opened" => [{Core2, :dialog_opened}],
    "ui.dialog_closed" => [{Core2, :dialog_closed}],
    "guard.decision" => [{Core2, :guard_decision}],
    "sandbox.changed" => [{Core2, :sandbox_changed}],
    "topic.settings_changed" => [{Core2, :topic_settings_changed}],
    "assumption.made" => [{Core2, :assumption_made}],
    "session.access_changed" => [{Core2, :access_changed}],
    "session.settings_changed" => [{Core2, :settings_changed}],
    "dev.committed" => [{Core2, :dev_committed}],
    "result.reviewed" => [{Core2, :result_reviewed}],
    "result.updated" => [{Core2, :result_updated}],
    "topic.archived" => [{Core2, :topic_archived}],
    "topic.unarchived" => [{Core2, :topic_archived}],
    "topic.renamed" => [{Core2, :topic_renamed}],
    "session.renamed" => [{Core2, :session_renamed}],
    "topic.merged" => [{Core2, :topic_merged}],
    "topic.unmerged" => [{Core2, :topic_merged}],
    "topic.root_moved" => [{Core2, :topic_root_moved}],
    "config.set" => [{Polianka.Projection.ConfigSet, :config_set}],
    "ledger.appended" => [{Ledger, :ledger_appended}],
    "grant.changed" => [{Ledger, :grant_changed}],
    "proposal.created" => [{Ledger, :proposal_created}],
    "proposal.resolved" => [{Ledger, :proposal_resolved}],
    "session.proposed" => [{Proposals, :session_proposed}],
    "session.proposal_revised" => [{Proposals, :session_proposal_revised}],
    "session.proposal_resolved" => [{Proposals, :session_proposal_resolved}],
    "watch.registered" => [{Watches, :watch_registered}],
    "watch.event" => [{Watches, :watch_event}],
    "watch.removed" => [{Watches, :watch_removed}],
    "watch.guard" => [{Watches, :watch_guard}],
    "intent.recorded" => [{Watches, :intent_recorded}],
    "intent.completed" => [{Watches, :intent_completed}],
    "session.handoff" => [{Watches, :session_handoff}],
    "studio.version" => [{StudioBuild, :studio_version}],
    "build.gate" => [{StudioBuild, :build_gate}],
    "worktree.changed" => [{StudioBuild, :worktree_changed}],
    "report.updated" => [{Reports, :report_updated}],
    "report.snapshot" => [{Reports, :report_snapshot}],
    "drift.flagged" => [{Signals, :drift_flagged}],
    "drift.cleared" => [{Signals, :drift_cleared}],
    "subagent.updated" => [{Subagents, :subagent_updated}],
    "subagent.reconcile" => [{Subagents, :subagent_reconcile}],
    "subagent.message" => [{Subagents, :subagent_message}]
  }

  def reducer_types, do: Map.keys(@reducers)

  # row 68 (TS archive.py delete_session): tables kept when a session is deleted (topic knowledge)
  @keep_on_delete ~w(sessions topics ledger_entries ledger_status_log grants topic_ingest watch_guards)

  @doc """
  `session.deleted` (payload `node`, `sessions` = it + its archived descendants): drops every row that
  belongs to those sessions and tombstones the ids so a later snapshot or spawn can't re-create them.
  """
  def session_deleted(st, ev) do
    p = ev["payload"] || %{}

    nodes =
      (List.wrap(p["sessions"]) ++ List.wrap(p["node"] || ev["node"])) |> Enum.filter(&is_binary/1) |> MapSet.new()

    if MapSet.size(nodes) == 0 do
      st
    else
      in? = &MapSet.member?(nodes, &1)
      watch_ids = st |> Db.where("watches", &in?.(&1["owner"])) |> MapSet.new(& &1["id"])

      st =
        Enum.reduce(Schema.tables() -- @keep_on_delete, st, fn t, st ->
          cols = Schema.cols(t)

          Db.delete_where(st, t, fn r ->
            ("node" in cols and in?.(r["node"])) or ("session" in cols and in?.(r["session"])) or
              (t == "watches" and in?.(r["owner"])) or (t == "watch_events" and MapSet.member?(watch_ids, r["watch"]))
          end)
        end)

      st
      |> Db.delete_where("sessions", &in?.(&1["id"]))
      |> Db.update_aux(:deleted_sessions, %{}, &Map.merge(&1, Map.new(nodes, fn n -> {n, true} end)))
    end
  end

  @recreates ~w(node.snapshot session.spawned session.status session.reopened)
  # per-id lookups of the tombstones: a scan of the sessions table cost every status event ~26ms on a big topic
  defp keep_deleted(st, type) when type in @recreates do
    case Db.aux(st, :deleted_sessions) do
      nil ->
        st

      dead ->
        Enum.reduce(
          Map.keys(dead),
          st,
          &if(Db.exists?(&2, "sessions", &1), do: Db.delete(&2, "sessions", &1), else: &2)
        )
    end
  end

  defp keep_deleted(st, _), do: st

  @doc "The per-topic config overrides a projection holds (`config.set`), `%{key_atom => value}`."
  defdelegate config(st), to: Polianka.Projection.ConfigSet

  def new, do: %{tables: %{}, aux: %{}, errors: []}

  @doc "A projection whose rows live in the topic's ETS table `tid` (see `Polianka.Projection.Store`)."
  def new_store(tid), do: %{tables: Store.new(tid), aux: %{}, errors: []}

  @doc """
  Identifies the state a decision was taken on: the map itself, or for a table-backed projection (one
  stable handle per topic) the topic's folded seq.
  """
  def version(%{tables: %Store{}}, topic), do: {:seq, topic, Tables.seq(topic)}
  def version(%Store{}, topic), do: {:seq, topic, Tables.seq(topic)}
  def version(proj, _topic), do: proj

  @doc "Drop the overlay of a store-backed state once its rows were committed to ETS (map states unchanged)."
  def clear_overlay(%{tables: %Store{} = s} = st), do: %{st | tables: Store.clear(s)}
  def clear_overlay(st), do: st

  def dropped?(type) do
    Enum.any?(Generated.dropped_events(), fn d ->
      if String.ends_with?(d, ".*"), do: String.starts_with?(type, String.trim_trailing(d, "*")), else: d == type
    end)
  end

  def apply(st, ev) do
    {st, rowid} =
      case ev["rowid"] do
        nil ->
          n = Db.aux(st, :rowid, 0) + 1
          {Db.put_aux(st, :rowid, n), n}

        r ->
          {Db.put_aux(st, :rowid, max(r, Db.aux(st, :rowid, 0))), r}
      end

    # Everything that reads the payload (upcast, inbox, reducers) runs under the rescue:
    # a bad event is logged, counted (`skipped/1`) and skipped, never crashes the folder.
    try do
      apply_event(st, ev, rowid)
    rescue
      e -> skip(st, rowid, ev["type"], Exception.message(e))
    end
  end

  @max_errors 100

  @doc "Number of events skipped because applying them raised."
  def skipped(st), do: Map.get(st, :skipped, 0)

  defp skip(st, rowid, type, msg) do
    require Logger
    Logger.warning("projection: skipped event rowid #{rowid} (#{inspect(type)}): #{msg}")

    st
    |> Map.update(:skipped, 1, &(&1 + 1))
    |> Map.update(:errors, [], &Enum.take([{rowid, type, msg} | &1], @max_errors))
  end

  defp apply_event(st, ev, rowid) do
    type = ev["type"]
    payload = Upcast.upcast(type, ev["payload"] || %{}, ev["v"] || 1)
    ev = ev |> Map.put("rowid", rowid) |> Map.put("payload", payload)
    st = note_ingest(st, ev)

    cond do
      # a reducer wins over the generated drop list (approval.delegated closes the open card)
      dropped?(type) and not is_map_key(@reducers, type) ->
        st

      true ->
        case Map.get(@reducers, type) do
          nil ->
            st

          fns ->
            st1 = Polianka.Projection.Inbox.note_event(st, ev, rowid)

            st1
            |> then(&Enum.reduce(fns, &1, fn {m, f}, acc -> Kernel.apply(m, f, [acc, ev]) end))
            |> keep_deleted(type)
        end
    end
  end

  defp note_ingest(st, %{"topic" => t, "seq" => seq} = ev) when is_binary(t) and is_integer(seq) do
    before_seqs = if Map.has_key?(st.aux, {:max_seq, t}), do: nil, else: Db.aux(st, {:seqs, t})
    st = Db.update_aux(st, {:seqs, t}, MapSet.new([seq]), &MapSet.put(&1, seq))
    # the highest seq is kept beside the set: `Enum.max/1` of a MapSet copies it, which made a restore quadratic.
    # An aux restored from before this key existed seeds it from the set once.
    st =
      Db.update_aux(st, {:max_seq, t}, seq, fn old -> max(old, seq) end)
      |> seed_max_seq(t, before_seqs)

    if ev["origin"] == "ext" do
      Db.update_aux(st, {:last_ext, t}, ev["received_at"], fn old ->
        if (ev["received_at"] || "") > (old || ""), do: ev["received_at"], else: old
      end)
    else
      st
    end
  end

  defp note_ingest(st, _), do: st

  defp seed_max_seq(st, _t, nil), do: st
  defp seed_max_seq(st, t, seqs), do: Db.update_aux(st, {:max_seq, t}, 0, &max(&1, Enum.max(seqs)))

  @doc "Rows of one derived table (rollups + topic_ingest applied), sorted by primary key."
  def rows(st, table) do
    st = settled(st)
    st |> Db.entries(table) |> Enum.map(fn {_, r} -> Map.delete(r, "_rowid") end)
  end

  @doc "One row of a table by primary key (rollups + topic_ingest applied), or nil."
  def row(st, table, key) do
    case st |> settled() |> Db.get(table, key) do
      nil -> nil
      r -> Map.delete(r, "_rowid")
    end
  end

  def tables, do: Schema.tables()

  @doc """
  Every derived table as `%{table => rows}` (rows sorted by primary key, rollups applied, `_rowid` dropped).
  The canonical comparison form for replay parity (`mix parity.capture`, test/parity): two projections
  of the same events are equal iff their dumps are equal.
  """
  def dump(st) do
    st = settled(st)
    Map.new(Schema.tables(), fn t -> {t, rows(st, t)} end)
  end

  # a Store-backed projection is finalized incrementally on every fold (`Changes.apply_with_changes/2`)
  defp settled(st), do: if(Db.store?(st), do: st, else: finalize(st))

  @doc "Recompute topic_ingest and the session/topic rollups (the hub's end-of-rebuild pass)."
  def finalize(st) do
    st = ingest(st)
    st |> Db.all("topics") |> Enum.map(& &1["id"]) |> Enum.reduce(st, &rollup_topic(&2, &1))
  end

  defp ingest(st) do
    st.aux
    |> Enum.filter(fn {k, _} -> match?({:seqs, _}, k) end)
    |> Enum.reduce(st, fn {{:seqs, t}, _}, st -> ingest_topic(st, t, 0) end)
  end

  @doc "topic_ingest for one topic, advancing the contiguous high from `from` (0 = from scratch)."
  def ingest_topic(st, t, from) do
    case Db.aux(st, {:seqs, t}) do
      nil ->
        st

      seqs ->
        row = Db.get(st, "topic_ingest", t) || Schema.new_row("topic_ingest", %{"topic" => t})
        declared = for g <- row["gaps"] || [], is_list(g), g != [], hd(g) != nil, do: {Enum.at(g, 0), Enum.at(g, 1)}
        ch = advance(seqs, from, declared)

        Db.replace(st, "topic_ingest", %{
          row
          | "contiguous_high" => ch,
            "max_seen" => Db.aux(st, {:max_seq, t}) || Enum.max(seqs),
            "last_event_at" => Db.aux(st, {:last_ext, t})
        })
    end
  end

  defp advance(seqs, ch, declared) do
    cond do
      MapSet.member?(seqs, ch + 1) ->
        advance(seqs, ch + 1, declared)

      true ->
        case Enum.find(declared, fn {a, b} -> is_number(a) and is_number(b) and a <= ch + 1 and ch + 1 <= b end) do
          nil -> ch
          {_, b} -> advance(seqs, b, declared)
        end
    end
  end

  # `now`: the nodes with an open inbox item of priority now (one inbox read per rollup, not one per session)
  defp display_status(now, s) do
    status = Map.get(s, "status")

    cond do
      status == "waiting_ask" -> "needs_you"
      MapSet.member?(now, Map.get(s, "id")) -> "needs_you"
      is_map_key(@rank, status) -> status
      true -> "idle"
    end
  end

  defp max_status(a, b), do: if(Map.fetch!(@rank, a) > Map.fetch!(@rank, b), do: a, else: b)

  # the columns the rollup reads (and compares before writing): a topic's session rows are wide, copying them whole
  # out of ETS was most of a status fold on a big topic
  @rollup_cols ~w(id parent status cost_usd rollup_status rollup_cost attention)

  def rollup_topic(st, topic) do
    sessions = Db.where_eq_cols(st, "sessions", %{"topic" => topic}, @rollup_cols)
    ids = MapSet.new(sessions, &Map.get(&1, "id"))
    children = Enum.group_by(sessions, &root_or_parent(ids, Map.get(&1, "parent")))
    {now, own_att} = open_inbox(st, topic)

    {tst, tcost, tatt, res} = rollup_roots(now, {children, own_att})

    st = write_rollups(st, sessions, res)

    Db.update(st, "topics", topic, %{"rollup_status" => tst, "cost_usd" => Float.round(tcost, 6), "attention" => tatt})
  end

  # nodes with an open priority-now item (any topic: an inbox item may sit in another topic than its node) and the
  # topic's open items per node, archived nodes left out
  defp open_inbox(st, topic) do
    open = Db.where_eq(st, "inbox_items", %{"state" => "open"})
    now = for i <- open, (i["priority"] || i["floor_priority"]) == "now", into: MapSet.new(), do: i["node"]
    archived? = fn node -> (Db.get(st, "sessions", node) || %{})["archived_at"] != nil end

    own_att =
      open
      |> Enum.filter(&(&1["topic"] == topic and (&1["node"] == nil or not archived?.(&1["node"]))))
      |> Enum.frequencies_by(& &1["node"])

    {now, own_att}
  end

  defp root_or_parent(ids, p), do: if(MapSet.member?(ids, p), do: p, else: nil)

  defp rollup_roots(now, {children, own_att} = idx) do
    {tst, tcost, tatt, res, _} =
      Enum.reduce(Map.get(children, nil, []), {"idle", 0.0, Map.get(own_att, nil, 0), %{}, true}, fn s,
                                                                                                     {tst, tcost, tatt,
                                                                                                      res, first} ->
        {{sst, c, a}, res} = rollup_walk(now, idx, s, 0, res)
        tst = if first, do: sst, else: max_status(sst, tst)
        {tst, tcost + c, tatt + a, res, false}
      end)

    {tst, tcost, tatt, res}
  end

  # `sessions` are the current rows: a rollup equal to the row is skipped without reading the row again (the same
  # no-op `Db.update/4` would make, minus one ETS copy of the row per session)
  defp write_rollups(st, sessions, res) do
    Enum.reduce(sessions, st, fn s, st ->
      id = Map.get(s, "id")

      case res do
        %{^id => {sst, c, a}} ->
          c = Float.round(c, 6)

          if Map.get(s, "rollup_status") === sst and Map.get(s, "rollup_cost") === c and Map.get(s, "attention") === a,
            do: st,
            else: Db.update(st, "sessions", id, %{"rollup_status" => sst, "rollup_cost" => c, "attention" => a})

        _ ->
          st
      end
    end)
  end

  # Status, cost and attention of one session folded over its children (depth capped at 10).
  defp rollup_walk(now, {children, own_att} = idx, s, depth, res) do
    id = Map.get(s, "id")
    start = {display_status(now, s), (Map.get(s, "cost_usd") || 0) * 1.0, Map.get(own_att, id, 0), res}

    {stt, cost, att, res} =
      case children do
        %{^id => cs} when depth <= 10 ->
          Enum.reduce(cs, start, fn c, {stt, cost, att, res} ->
            {{cst, ccost, catt}, res} = rollup_walk(now, idx, c, depth + 1, res)
            {max_status(cst, stt), cost + ccost, att + catt, res}
          end)

        _ ->
          start
      end

    {{stt, cost, att}, Map.put(res, id, {stt, cost, att})}
  end
end
