defmodule Polianka.Projection.Watches do
  @moduledoc "Port of hub watches/__init__.py reducers."
  import Polianka.Projection.Util
  alias Polianka.Projection.{Db, Inbox, Core}

  @alert ["failed", "stalled", "idle", "error"]
  @terminal %{"done" => "done", "failed" => "failed", "expired" => "expired"}

  defp item(st, ev, o) do
    {st, _} = Inbox.create_item(st, ev, o)
    st
  end

  defp audit(st, ev, node, kind, why, undo) do
    Core.audit(st, ev, %{
      "node" => node,
      "kind" => kind,
      "actor" => "auto",
      "takeaway" => por(ev["takeaway"], ev["type"]),
      "why" => jd_if(why),
      "undo" => jd_if(undo)
    })
  end

  def floor_for_watch(st, owner) do
    if Inbox.session_status(st, owner) == "waiting_watch",
      do: {"soon", false, "floor:C.waiting_watch", "the owning session waits on this watch"},
      else: {"fyi", false, "floor:C.watch", ""}
  end

  defp watch_event_ids(st, wid),
    do: st |> Db.where("watch_events", &(&1["watch"] == wid)) |> MapSet.new(& &1["event_id"])

  # wakes a pre-queue hub could not deliver (owner down), kept for its restore after a restart: only events and
  # checkpoints of that shape carry them, a current hub's registered payload has neither key
  defp held_list(w) do
    case por(w["held_wakes"], w["pending_wakes"]) do
      l when is_list(l) -> Enum.filter(l, &is_map/1)
      _ -> []
    end
  end

  @pause_keys ["paused_by", "paused_at"]

  def watch_registered(st, ev) do
    w = ev["payload"]
    wid = w["id"]

    if not truthy?(wid) do
      st
    else
      st = Db.replace(st, "watches", keep_checkpoint(watch_row(ev, w, wid), Db.get(st, "watches", wid), w))
      ids = watch_event_ids(st, wid)

      Db.update_where(
        st,
        "inbox_items",
        fn i ->
          i["source_type"] == "watch" and i["state"] == "open" and is_binary(i["subkind"]) and
            String.starts_with?(i["subkind"], "watch:") and MapSet.member?(ids, i["source_id"])
        end,
        %{"node" => w["owner"]}
      )
    end
  end

  # a re-announce (owner change, rename, edit, pause) carries no live state: keep the checkpoint the row already has,
  # and record in it whether the watch is paused, so a restart restores a paused watch paused
  defp keep_checkpoint(row, old, w) do
    c = ckpt_map(old && old["checkpoint"]) |> Map.drop(@pause_keys) |> Map.merge(Map.take(w, @pause_keys))

    row =
      if old,
        do:
          Enum.reduce(["last_check_at", "next_check_at"], row, fn k, r ->
            if r[k] == nil, do: Map.put(r, k, old[k]), else: r
          end),
        else: row

    Map.put(row, "checkpoint", if(c == %{}, do: nil, else: c))
  end

  defp ckpt_map(c) when is_map(c), do: c

  defp ckpt_map(c) when is_binary(c) do
    case JSON.decode(c) do
      {:ok, m} when is_map(m) -> m
      _ -> %{}
    end
  end

  defp ckpt_map(_), do: %{}

  defp watch_row(ev, w, wid) do
    checks = por(w["checks"], %{})
    prog = por(w["progress"], %{})
    spec = por(w["spec"], %{})
    guard = por(g(spec, "guard"), w["guard"], "jobs")

    %{
      "id" => wid,
      "topic" => ev["topic"],
      "owner" => por(w["owner"], ev["node"], ""),
      "name" => por(w["name"], wid),
      "title" => w["title"],
      "spec" => spec,
      "state" => por(w["state"], "armed"),
      "guard" => if(is_binary(guard), do: guard, else: "jobs"),
      "pct" => g(prog, "pct"),
      "eta" => g(prog, "eta"),
      "last_check_at" => g(checks, "last_at"),
      "next_check_at" => g(checks, "next_at"),
      "last_kind" => g(por(w["last_event"], %{}), "kind"),
      "last_digest" => w["last_digest"],
      "alerts" => jd_if(w["alerts"]),
      "created_at" => por(w["created_at"], ev["ts"]),
      "ended_at" => w["ended_at"],
      "updated_at" => ev["received_at"],
      "process_node" => w["process_node"],
      "owner_history" => por(w["owner_history"], []),
      "sandboxed" => if(w["sandboxed"] == nil, do: nil, else: bool_int(w["sandboxed"])),
      "intent" => w["intent"],
      "end_reason" => w["end_reason"],
      "held" => jd_if(held_list(w))
    }
  end

  defp open_wake(st, %{"payload" => %{"wake" => id} = p} = ev) when is_binary(id) do
    Db.insert_ignore!(st, "watch_wakes", %{
      "id" => id,
      "topic" => ev["topic"],
      "watch" => p["watch"],
      "owner" => ev["node"],
      "kind" => p["kind"],
      "digest" => p["digest"],
      "state" => "queued",
      "at" => ev["ts"]
    })
  end

  defp open_wake(st, _ev), do: st

  defp resolve_watch_items(st, wid, at, reason) do
    ids = watch_event_ids(st, wid)

    st
    |> Db.where(
      "inbox_items",
      &(&1["source_type"] == "watch" and &1["state"] == "open" and MapSet.member?(ids, &1["source_id"]))
    )
    |> Enum.sort_by(& &1["id"])
    |> Enum.reduce(st, fn it, st ->
      Inbox.resolve_item(st, "watch", it["source_id"], "auto_resolved", "source", reason, at)
    end)
  end

  # the wake outbox: a transition event that wakes its owner opens a row; "wake" events mark rows delivered or held
  def watch_event(st, %{"payload" => %{"kind" => "wake"} = p} = ev), do: wake_marked(st, ev, p)
  def watch_event(st, %{"payload" => %{"kind" => "checkpoint", "watch" => wid} = p}), do: checkpointed(st, wid, p)
  def watch_event(st, ev), do: transitioned(st, ev)

  defp wake_marked(st, ev, p) do
    Enum.reduce(List.wrap(p["wakes"]), st, fn id, st ->
      if is_binary(id) and Db.get(st, "watch_wakes", id),
        do:
          Db.update(st, "watch_wakes", id, %{
            "state" => p["state"],
            "done_at" => if(p["state"] == "delivered", do: ev["ts"])
          }),
        else: st
    end)
  end

  # periodic checkpoint of an armed watch's live state (check times, progress samples, log size, alerts): restore
  # resumes from it instead of starting the counters over, and the pages show real last/next check times
  defp checkpointed(st, wid, p) do
    case Db.get(st, "watches", wid) do
      %{"state" => "armed"} ->
        c = por(p["state"], %{})
        checks = por(c["checks"], %{})

        c = Map.merge(c, Map.take(ckpt_map(Db.get(st, "watches", wid)["checkpoint"]), @pause_keys))

        Db.update(st, "watches", wid, %{
          "checkpoint" => jd_if(c),
          "last_check_at" => g(checks, "last_at"),
          "next_check_at" => g(checks, "next_at")
        })

      _ ->
        st
    end
  end

  defp transitioned(st, ev) do
    st = open_wake(st, ev)
    p = ev["payload"]
    wid = p["watch"]
    kind = p["kind"]
    at = ev["received_at"]

    st =
      Db.insert_ignore!(st, "watch_events", %{
        "event_id" => ev["id"],
        "watch" => wid,
        "ts" => ev["ts"],
        "kind" => kind,
        "pct" => p["pct"],
        "eta" => p["eta"],
        "digest" => p["digest"],
        "event_rowid" => ev["rowid"]
      })

    w = Db.get(st, "watches", wid)
    sets = %{"last_kind" => kind, "last_digest" => p["digest"], "updated_at" => at, "last_check_at" => ev["ts"]}
    sets = if p["pct"] != nil, do: Map.put(sets, "pct", p["pct"]), else: sets
    sets = if p["eta"] != nil, do: Map.put(sets, "eta", p["eta"]), else: sets

    sets =
      if Map.has_key?(@terminal, kind),
        do: Map.merge(sets, %{"state" => @terminal[kind], "ended_at" => ev["ts"]}),
        else: sets

    st = if w, do: Db.update(st, "watches", wid, sets), else: st
    owner = if w, do: w["owner"], else: ev["node"]

    st =
      if kind in ["progress", "done", "recovered"],
        do: resolve_watch_items(st, wid, at, if(kind != "done", do: "recovered", else: "done")),
        else: st

    if kind in @alert, do: alert_item(st, ev, w, wid, kind, owner), else: st
  end

  defp alert_item(st, ev, w, wid, kind, owner) do
    {tier, prot, rule, reason} = floor_for_watch(st, owner)
    reason = if kind == "stalled", do: por(reason, "no log growth"), else: reason
    name = if w, do: w["name"], else: wid
    name_s = if is_binary(name), do: name, else: inspect(name)

    grp =
      name_s
      |> String.split("-")
      |> then(fn parts -> if length(parts) > 1, do: Enum.drop(parts, -1) |> Enum.join("-"), else: name_s end)

    item(st, ev,
      source_type: "watch",
      source_id: ev["id"],
      subkind: "watch:#{kind}",
      takeaway: take(por(ev["takeaway"], "#{name_s} #{kind}"), 200),
      tier: tier,
      protected: prot,
      rule: rule,
      reason: por(reason, "watch #{kind}"),
      node: owner,
      group_key: "watch:#{grp}"
    )
  end

  def watch_removed(st, ev) do
    p = ev["payload"]
    wid = p["watch"]

    st
    |> Db.update("watches", wid, fn r ->
      Map.merge(r, %{
        "state" => "removed",
        "end_reason" => p["reason"],
        "ended_at" => if(r["ended_at"] == nil, do: ev["ts"], else: r["ended_at"]),
        "updated_at" => ev["received_at"]
      })
    end)
    |> resolve_watch_items(wid, ev["received_at"], "watch removed")
  end

  def watch_guard(st, ev) do
    p = ev["payload"]
    grp = por(p["group"], "jobs")
    s = p["state"]
    old = Db.get(st, "watch_guards", {ev["topic"], grp})
    kind = por(p["kind"], "advisory")
    why = por(p["why"], %{})

    why =
      if s == "tripped",
        do: Map.merge(why, %{"kind" => kind, "cooldown_until" => p["cooldown_until"], "trip_event" => ev["id"]}),
        else: why

    st =
      Db.replace(st, "watch_guards", %{
        "topic" => ev["topic"],
        "grp" => grp,
        "state" => s,
        "failures" => p["failures"],
        "threshold" => p["threshold"],
        "tripped_at" => if(s == "tripped", do: ev["ts"], else: g(old, "tripped_at")),
        "reset_at" => if(s == "reset", do: ev["ts"], else: g(old, "reset_at")),
        "why" => if(s == "tripped", do: why, else: nil)
      })

    cond do
      s == "tripped" and (truthy?(p["repeat"]) or kind == "hard") -> guard_tripped(st, ev, p, grp, kind)
      s == "reset" -> guard_reset(st, ev, grp)
      true -> st
    end
  end

  defp guard_tripped(st, ev, p, grp, kind) do
    st
    |> Db.put_aux({:guard_group, ev["id"]}, Map.get(p, "group", "jobs"))
    |> item(ev,
      source_type: "watch",
      source_id: ev["id"],
      subkind: "watch:guard",
      takeaway: take(por(ev["takeaway"], "Guard '#{grp}' tripped"), 200),
      tier: "fyi",
      protected: false,
      rule: if(kind != "hard", do: "watch_guard.repeat", else: "watch_guard.hard"),
      reason:
        if(kind != "hard",
          do: "keeps tripping; the manager can clear it",
          else: "runaway stopped; the manager can clear it"
        ),
      node: nil
    )
  end

  defp guard_reset(st, ev, grp) do
    st
    |> Db.where(
      "inbox_items",
      &(&1["source_type"] == "watch" and &1["subkind"] == "watch:guard" and &1["state"] == "open" and
          &1["topic"] == ev["topic"])
    )
    |> Enum.sort_by(& &1["id"])
    |> Enum.reduce(st, fn it, st ->
      case Db.aux(st, {:guard_group, it["source_id"]}, :missing) do
        ^grp -> Inbox.resolve_item(st, "watch", it["source_id"], "done", "source", "guard reset", ev["received_at"])
        _ -> st
      end
    end)
  end

  def intent_recorded(st, ev) do
    p = ev["payload"]
    iid = p["id"]

    if not truthy?(iid) do
      st
    else
      det = por(p["details"], %{})

      Db.replace(st, "intents", %{
        "id" => iid,
        "topic" => ev["topic"],
        "node" => por(p["node"], ev["node"]),
        "action" => p["action"],
        "auto" => bool_int(p["auto"]),
        "summary" => g(det, "summary"),
        "cmd" => g(det, "cmd"),
        "began_at" => por(p["ts"], ev["ts"]),
        "ended_at" => nil,
        "outcome" => nil,
        "verdict" => nil,
        "extracted" => nil,
        "watch" => nil,
        "outputs" => jd_if(g(det, "outputs")),
        "by" => nil,
        "note" => nil,
        "details" => det
      })
    end
  end

  def intent_completed(st, ev) do
    p = ev["payload"]
    iid = p["intent"]
    sets = %{"outcome" => p["outcome"], "ended_at" => ev["ts"]}

    sets =
      Enum.reduce(["verdict", "by", "note", "watch", "extracted"], sets, fn k, s ->
        if p[k] != nil, do: Map.put(s, k, p[k]), else: s
      end)

    st = Db.update(st, "intents", iid, sets)

    if p["by"] == "recovery",
      do: audit(st, ev, ev["node"], "recovery", p["why"], %{"op" => "intent_resolve", "args" => %{"intent" => iid}}),
      else: st
  end

  def session_handoff(st, ev) do
    p = ev["payload"]

    if p["approved"] == "auto_away" or p["quality"] == "fallback" do
      st
      |> item(ev,
        source_type: "proposal",
        source_id: ev["id"],
        subkind: "proposal:handoff_done",
        takeaway: take(por(ev["takeaway"], "session handed off"), 200),
        tier: "fyi",
        protected: false,
        rule: "floor:I10.handoff_done",
        reason: "handed off to a fresh session",
        node: ev["node"]
      )
      |> audit(ev, ev["node"], "handoff", p["why"], nil)
    else
      st
    end
  end
end
