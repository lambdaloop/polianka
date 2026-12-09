defmodule Polianka.Projection.Inbox do
  @moduledoc "Port of `polianka_hub/inbox/__init__.py`: rule floors and the inbox item lifecycle (triage is a dropped type)."
  import Polianka.Projection.Util
  alias Polianka.Projection.Db
  alias Polianka.Projection.Reports

  @rank %{"fyi" => 0, "soon" => 1, "now" => 2}
  @class_label %{
    "publish" => "git push / release",
    "data_delete" => "deletes data",
    "upload" => "uploads off this machine",
    "build_spec" => "approve build spec",
    "access" => "more access",
    "action" => "run an action",
    "fix_diff" => "approve fix",
    "treevee_launch" => "approve treevee launch",
    "sandbox_unavailable" => "sandbox unavailable"
  }
  @dialog_grace_s 120

  def rank(t), do: Map.fetch!(@rank, t)

  def why(summary, rule, evidence \\ []),
    do: %{"summary" => summary, "by" => "rule", "rule" => rule, "model" => nil, "evidence" => evidence}

  def session_status(_st, nil), do: nil
  def session_status(st, sid), do: g(Db.get(st, "sessions", sid), "status")

  @doc """
  An ask the topic's access routes to the manager (Lili allowed it; the manager answers it). Such an ask is
  never a card or prompt for Lili, pending or answered.
  """
  def manager_routed?(%{} = ask) do
    route = g(ask["access"], "route") || ask["route"]

    not start_card?(ask) and
      (route == "manager" or (route != "lili" and (broker_card?(ask) or spec_card?(ask))))
  end

  def manager_routed?(_), do: false

  @doc """
  A session's start card (not a failed start's Retry/Stop): only Lili starts a session, so it is hers in every
  topic, whatever route an older card was stamped with.
  """
  def start_card?(%{} = ask) do
    acc = ask["access"]
    is_map(acc) and acc["op"] == "start" and acc["failed"] in [nil, false, ""]
  end

  def start_card?(_), do: false

  # a broker card (job, publish, upload, delete) is the manager's in every topic: a card made by an edge that
  # did not mark it (older code) is still the manager's, never Lili's
  defp broker_card?(ask),
    do:
      to_string(ask["irreversible_class"]) in ~w(jobs publish upload data_delete) and
        String.starts_with?(to_string(ask["id"]), "br")

  # a build spec card is the manager's too, answered or not, unless Lili reopened it (undo) or the topic keeps
  # specs with her (those cards carry route "lili"); rows made before the route was stamped are still the manager's
  defp spec_card?(ask),
    do: (ask["irreversible_class"] == "build_spec" and not truthy?(ask["reopened"])) or fast_spec?(ask)

  @doc """
  The non-blocking "small fix started" review card a builder's `hub_spec submit` (label fix) opens: Fine as a small
  fix, or Needs a full spec. It is a spec decision, so it follows the same route as a build spec card.
  """
  def fast_spec?(%{} = ask) do
    g = ask["gate"]
    is_map(g) and g["module"] == "spec" and truthy?(g["fast"]) and ask["irreversible_class"] in [nil, ""]
  end

  def fast_spec?(_), do: false

  @doc "Rows without the manager-routed asks: what every Lili-facing ask list shows."
  def for_lili(rows), do: Enum.reject(List.wrap(rows), &manager_routed?/1)

  @doc "Inbox items without those of a manager-routed ask in `asks` (the asks of the same topic)."
  def items_for_lili(items, asks) do
    routed = for a <- asks, manager_routed?(a), into: MapSet.new(), do: a["id"]
    Enum.reject(items, &routed_item?(&1, routed))
  end

  defp routed_item?(%{"source_type" => t, "source_id" => id}, routed) when t in ["ask", "dialog"],
    do: MapSet.member?(routed, id)

  defp routed_item?(_, _), do: false

  def floor_for_ask(st, ask) do
    cls = ask["irreversible_class"]
    warning = por(ask["warning"], %{})
    blocking = Map.get(ask, "blocking", true) != false
    asker = por(ask["session"], ask["node"])
    waiting = session_status(st, asker) == "waiting_ask"

    cond do
      manager_routed?(ask) ->
        {"fyi", false, "floor:A.manager_route", "your manager answers this"}

      cls == "sandbox_unavailable" ->
        {"now", true, "floor:A.sandbox_unavailable", "sandbox unavailable — sessions wait for your choice"}

      g(warning, "style") == "destructive" or cls == "data_delete" ->
        destructive_floor(warning)

      cls == "access" ->
        access_floor(ask)

      cls == "action" ->
        {"now", true, "floor:A.action", "needs you: #{@class_label[cls]}"}

      cls in ["build_spec", "fix_diff", "treevee_launch"] ->
        {"soon", false, "floor:A.#{cls}", "needs you: #{@class_label[cls]}"}

      blocking and waiting ->
        {"now", true, "floor:A.blocking_waiting", "1 session idle on this"}

      blocking and cls in ["publish", "upload"] ->
        {"now", false, "floor:A.#{cls}", "needs you: #{@class_label[cls]}"}

      blocking or ask["kind"] == "review" ->
        {"soon", false, "floor:A.blocking", "the session continues with its meanwhile work"}

      true ->
        {"fyi", false, "floor:A.nonblocking", ""}
    end
  end

  defp destructive_floor(warning) do
    loses = por(g(warning, "loses"), [])
    files = loses |> Enum.map(&to_int(g(&1, "files"))) |> Enum.sum()

    {"now", false, "floor:A.destructive",
     if(truthy?(loses), do: "DESTRUCTIVE: deletes #{files} files", else: "needs you: deletes data")}
  end

  defp access_floor(ask) do
    op = g(por(ask["access"], %{}), "op")

    {"now", true, "floor:A.access_#{if op == "start", do: "start", else: "request"}",
     "needs you: #{if op == "start", do: "start session", else: "more access"}"}
  end

  defp to_int(nil), do: 0
  defp to_int(n) when is_integer(n), do: n
  defp to_int(n) when is_float(n), do: trunc(n)
  defp to_int(s) when is_binary(s), do: Reports.to_i(s)
  defp to_int(true), do: 1
  defp to_int(_), do: 0

  def floor_for_turn_error(st, node) do
    s = session_status(st, node)

    running =
      if node, do: length(Db.where_eq(st, "sessions", %{"parent" => node, "status" => "working"})), else: 0

    name =
      case Db.get(st, "sessions", node) do
        nil -> node || "session"
        r -> r["name"]
      end

    if s == "errored" and running == 0,
      do: {"now", false, "floor:B.errored_idle", "#{name} stopped with an error; nothing else running"},
      else: {"soon", false, "floor:B.errored", "the turn ended with an error"}
  end

  # ------------------------------------------------- retryable turn errors, grouped per topic
  def grouped_turn_error?(p), do: truthy?(g(p, "retryable")) and has?(p, "auto_retrying")

  @doc "Event facts the retry groups read from the log; call for every turn.error / turn.ended."
  def note_event(st, %{"type" => "turn.error"} = ev, rowid) do
    Db.update_aux(st, :last_turn_error, %{}, &Map.put(&1, ev["node"], {rowid, ev["topic"], ev["payload"] || %{}}))
  end

  def note_event(st, %{"type" => "turn.ended", "node" => node} = ev, rowid) when node != nil do
    if g(ev["payload"], "outcome") in ["errored", "aborted"],
      do: st,
      else: Db.update_aux(st, :last_fine_turn_end, %{}, &Map.put(&1, node, rowid))
  end

  def note_event(st, _, _), do: st

  defp fine_after?(st, node, rid), do: Map.get(Db.aux(st, :last_fine_turn_end, %{}), node, -1) > rid

  def retry_group_members(st, item) do
    start = Map.get(Db.aux(st, :item_rowid, %{}), item["id"], 0)
    cls = (item["group_key"] || "") |> String.split(":", parts: 2) |> List.last()

    Db.aux(st, :last_turn_error, %{})
    |> Enum.filter(fn {_n, {rid, topic, _}} -> topic == item["topic"] and rid >= start end)
    |> Enum.sort_by(fn {_n, {rid, _, _}} -> rid end)
    |> Enum.flat_map(fn {node, {rid, _, p}} ->
      s = Db.get(st, "sessions", node)

      cond do
        not grouped_turn_error?(p) or por(p["error_class"], "other") != cls ->
          []

        s == nil or s["status"] in ["stopped", "complete", "archived"] ->
          []

        fine_after?(st, node, rid) ->
          []

        true ->
          [
            %{
              "node" => node,
              "name" => s["name"],
              "auto_retrying" => truthy?(p["auto_retrying"]),
              "label" => por(p["label"], "error")
            }
          ]
      end
    end)
  end

  def group_takeaway(members) do
    n = length(members)
    label = hd(members)["label"]
    who = if n > 1, do: "#{n} sessions", else: hd(members)["name"]
    verb = if n > 1, do: "are", else: "is"

    if Enum.any?(members, & &1["auto_retrying"]),
      do: "#{who} #{verb} blocked by #{label}, auto-retrying",
      else: "#{who} #{verb} blocked by #{label}; auto-retry has stopped"
  end

  def refresh_retry_groups(st, nil, _at), do: st

  def refresh_retry_groups(st, topic, at) do
    st
    |> Db.where("inbox_items", fn i ->
      i["topic"] == topic and i["source_type"] == "turn_error" and i["state"] == "open" and
        String.starts_with?(i["group_key"] || "", "retry:")
    end)
    |> Enum.sort_by(& &1["id"])
    |> Enum.reduce(st, fn it, st ->
      case retry_group_members(st, it) do
        [] ->
          resolve_item(st, "turn_error", it["source_id"], "auto_resolved", "source", "recovered on its own", at)

        mem ->
          tk = group_takeaway(mem)

          st =
            if tk != it["takeaway"],
              do: Db.update(st, "inbox_items", it["id"], %{"takeaway" => tk, "updated_at" => at}),
              else: st

          if Enum.any?(mem, & &1["auto_retrying"]),
            do: st,
            else: raise_floor(st, it["id"], "now", false, "floor:B.retry_stopped", "automatic retries have stopped", at)
      end
    end)
  end

  def floor_for_dialog(st, topic, payload, opened_ts, at) do
    presence = g(Db.get(st, "topics", topic), "presence")

    cond do
      not truthy?(g(payload, "remote_answerable")) ->
        {"soon", false, "floor:D.terminal", "root waiting on a terminal dialog — open terminal"}

      presence == "present" and opened_ts != nil and at != nil and at - opened_ts < @dialog_grace_s ->
        {"soon", false, "floor:D.present_grace", "a dialog is waiting for an answer"}

      true ->
        {"now", true, "floor:D.dialog", "a dialog is waiting for an answer"}
    end
  end

  # ------------------------------------------------------------- item lifecycle
  @doc "Returns {state, item_id | nil}. `opts`: source_type, source_id, subkind, takeaway, tier, protected, rule, reason, node, score, group_key."
  def create_item(st, ev, o) do
    iid = derived_id("x", ev["id"])
    ts = ev["received_at"]
    tk = o[:takeaway] || ""
    w = why(por(o[:reason], o[:rule]), o[:rule], [%{"ref" => ev["id"], "excerpt" => take(tk, 200)}])

    vals = %{
      "id" => iid,
      "topic" => ev["topic"],
      "node" => o[:node],
      "source_type" => o[:source_type],
      "source_id" => o[:source_id],
      "source_event" => ev["id"],
      "subkind" => o[:subkind],
      "takeaway" => tk,
      "floor_priority" => o[:tier],
      "protected_now" => bool_int(o[:protected]),
      "score" => o[:score] || 0.0,
      "default_reason" => o[:reason] || "",
      "why" => w,
      "state" => "open",
      "group_key" => o[:group_key],
      "created_at" => ts,
      "updated_at" => ts
    }

    if Db.exists?(st, "inbox_items", iid) or by_source(st, o[:source_type], o[:source_id]) != nil do
      {st, nil}
    else
      st = st |> Db.replace("inbox_items", vals) |> Db.update_aux(:item_rowid, %{}, &Map.put(&1, iid, ev["rowid"]))
      st = Db.update_aux(st, :item_by_source, %{}, &Map.put(&1, {o[:source_type], o[:source_id]}, iid))
      {st, iid}
    end
  end

  def by_source(st, type, id) do
    case Map.get(Db.aux(st, :item_by_source, %{}), {type, id}) do
      nil -> nil
      iid -> Db.get(st, "inbox_items", iid)
    end
  end

  def raise_floor(st, iid, tier, protected, rule, reason, at) do
    r = Db.get(st, "inbox_items", iid)

    if r == nil or r["state"] != "open" do
      st
    else
      r2 =
        if rank(tier) > rank(r["floor_priority"]) do
          r1 = %{
            r
            | "floor_priority" => tier,
              "default_reason" => reason,
              "why" => why(por(reason, rule), rule),
              "updated_at" => at
          }

          if r["priority"] != nil and rank(r["priority"]) < rank(tier),
            do: %{r1 | "priority" => tier, "moved_from" => nil, "moved_why" => nil},
            else: r1
        else
          r
        end

      r3 =
        if protected and not truthy?(r["protected_now"]), do: %{r2 | "protected_now" => 1, "updated_at" => at}, else: r2

      Db.replace(st, "inbox_items", r3)
    end
  end

  def resolve_item(st, source_type, source_id, state, resolved_by, reason, at) do
    case by_source(st, source_type, source_id) do
      %{"state" => "open", "id" => id} ->
        Db.update(st, "inbox_items", id, %{
          "state" => state,
          "resolved_by" => resolved_by,
          "resolved_reason" => reason,
          "resolved_at" => at,
          "closed_at" => at,
          "updated_at" => at
        })

      _ ->
        st
    end
  end

  def recompute_node_floors(st, node, at) do
    # where_eq keeps the column match in ETS: a full-table `where` here ran on every status change and made a
    # topic restore quadratic in its inbox size
    asked = st |> Db.where_eq("asks", %{"session" => node}) |> MapSet.new(& &1["id"])

    st =
      st
      |> Db.where_eq("inbox_items", %{"state" => "open"}, fn i ->
        i["source_type"] in ["ask", "turn_error"] and
          (i["node"] == node or (i["source_type"] == "ask" and MapSet.member?(asked, i["source_id"])) or
             (i["source_type"] == "turn_error" and MapSet.member?(asked, i["source_id"])))
      end)
      |> Enum.sort_by(& &1["id"])
      |> Enum.reduce(st, fn it, st -> recompute_item(st, it, at) end)

    if session_status(st, node) == "waiting_watch" do
      st
      |> Db.where_eq("inbox_items", %{"state" => "open", "source_type" => "watch", "node" => node}, fn i ->
        i["subkind"] in ["watch:failed", "watch:stalled", "watch:idle", "watch:error"]
      end)
      |> Enum.reduce(st, fn it, st ->
        raise_floor(st, it["id"], "soon", false, "floor:C.waiting_watch", "the owning session waits on this watch", at)
      end)
    else
      st
    end
  end

  defp recompute_item(st, %{"source_type" => "turn_error", "group_key" => gk}, _at) when gk != nil, do: st

  defp recompute_item(st, %{"source_type" => "ask"} = it, at) do
    case Db.get(st, "asks", it["source_id"]) do
      nil ->
        st

      a ->
        ask = %{
          "irreversible_class" => a["irreversible_class"],
          "warning" => a["warning"],
          "blocking" => truthy?(a["blocking"]),
          "session" => a["session"],
          "node" => a["node"],
          "kind" => a["kind"],
          "access" => a["access"]
        }

        {t, p, r, why} = floor_for_ask(st, ask)
        raise_floor(st, it["id"], t, p, r, why, at)
    end
  end

  defp recompute_item(st, it, at) do
    {t, p, r, why} = floor_for_turn_error(st, it["node"])
    raise_floor(st, it["id"], t, p, r, why, at)
  end
end
