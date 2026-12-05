defmodule Polianka.Root.Obligations do
  @moduledoc """
  Who waits on whom (port of runtime/obligations.ts), derivation part. Pure over a view:

      %{root_sid, asks: [ask], actions_queued: [q], children: [%{"s" => s, "run" => run}] (insertion order),
        store: %{"waits", "needs", "msgs", "nudged"}}

  `waits`/`needs` may be maps or ordered `[{k, v}]` lists (JS object order). Store mutations
  (declare_waiting, satisfy, notes, ack, forget) are small map edits kept with the caller's state.
  """
  alias Polianka.Root.Text

  @overdue_ms 10 * 60_000
  def overdue_ms, do: @overdue_ms

  defp child(v, sid), do: Enum.find(v.children, &(&1["s"]["id"] == sid))

  defp name(_v, "lili"), do: "Lili"
  defp name(%{root_sid: r}, r), do: "manager"

  defp name(v, sid) do
    case child(v, sid) do
      %{"s" => %{"name" => n}} when is_binary(n) -> n
      _ -> sid
    end
  end

  defp live?(%{root_sid: r}, r), do: true

  defp live?(v, sid) do
    case child(v, sid) do
      nil -> false
      c -> to_string(c["s"]["status"]) not in ["stopped", "complete"]
    end
  end

  defp pairs(nil), do: []
  defp pairs(m) when is_map(m), do: Enum.to_list(m)
  defp pairs(l) when is_list(l), do: l

  defp row(v, now, kind, owner, owed_by, ref, since, text) do
    if !live?(v, owner) or (owed_by != "lili" and !live?(v, owed_by)) do
      []
    else
      t = if is_binary(since), do: Text.parse_iso_ms(since), else: nil

      [
        %{
          "id" => "#{kind}:#{owner}:#{ref}",
          "kind" => kind,
          "owner" => owner,
          "owner_name" => name(v, owner),
          "owed_by" => owed_by,
          "owed_by_name" => name(v, owed_by),
          "ref" => ref,
          "since" => Text.iso(t || now),
          "age_s" => if(t, do: max(0, Text.js_round((now - t) / 1000)), else: 0),
          "text" => Text.truncate(text || "", 140)
        }
      ]
    end
  end

  def list(v, now) do
    root = v.root_sid
    st = v.store || %{}
    r = &row(v, now, &1, &2, &3, &4, &5, &6)

    asks =
      Enum.flat_map(
        v[:asks] || [],
        &r.("ask", &1["session"] || &1["node"] || root, "lili", &1["id"], &1["created_at"], &1["takeaway"] || "")
      )

    acts =
      Enum.flat_map(
        v[:actions_queued] || [],
        &r.("action", &1["session"], "lili", &1["id"], &1["queued_at"], "#{&1["summary"]} waits for #{&1["behind"]}")
      )

    kids = Enum.flat_map(v.children, &child_rows(v, r, &1))
    msgs = Enum.flat_map(st["msgs"] || [], &r.("message", &1["from"], root, &1["from"], &1["at"], &1["text"]))

    Enum.sort_by(asks ++ acts ++ kids ++ wait_rows(v, r, st) ++ need_rows(root, r, st) ++ msgs, & &1["age_s"], :desc)
  end

  defp wait_rows(v, r, st) do
    for {sid, ws} <- pairs(st["waits"]),
        w <- ws,
        row <- r.("waiting_on", sid, w["target"], w["target"], w["since"], "waits for #{name(v, w["target"])}"),
        do: row
  end

  defp need_rows(root, r, st) do
    for {sid, n} <- pairs(st["needs"]),
        !n["acked_at"],
        row <-
          r.(
            "report",
            sid,
            root,
            sid,
            n["since"],
            "#{n["reason"]}#{if n["next"], do: " (next: manager)", else: ""}: #{n["takeaway"]}"
          ),
        do: row
  end

  defp child_rows(v, r, %{"s" => s, "run" => run}) do
    at = run["sentAt"] || %{}

    sends =
      Enum.flat_map(run["sentTo"] || [], fn tid ->
        t = child(v, tid)

        if t && (t["run"]["active"] || (t["s"]["pending_inputs"] || []) != []) do
          since =
            cond do
              at[tid] -> Text.iso(at[tid])
              run["startedAt"] -> Text.iso(run["startedAt"])
              true -> nil
            end

          r.("send", s["id"], tid, tid, since, "waits for #{t["s"]["name"]}'s reply")
        else
          []
        end
      end)

    paused =
      if s["status"] == "paused" and (s["interrupted"] || %{})["mid_turn"],
        do:
          r.(
            "paused",
            s["id"],
            "lili",
            s["id"],
            s["interrupted"]["since"],
            "paused mid-turn (#{s["status_reason"] || "paused"})"
          ),
        else: []

    sends ++ paused
  end

  def for_session(v, sid, now) do
    list(v, now)
    |> Enum.filter(&(&1["owner"] == sid))
    |> Enum.take(4)
    |> Enum.map(&Map.take(&1, ~w(owed_by owed_by_name kind ref since text)))
  end

  def lines(v, sid, now) do
    mine = Enum.filter(list(v, now), &(sid == nil or sid == v.root_sid or &1["owner"] == sid or &1["owed_by"] == sid))

    if mine == [] do
      []
    else
      ["Who waits on whom:"] ++
        Enum.map(
          Enum.take(mine, 12),
          &"- #{&1["owner_name"]} waits on #{&1["owed_by_name"]} · #{age_text(&1["age_s"])} (#{&1["kind"]} #{&1["ref"]}): #{&1["text"]}"
        ) ++
        if(length(mine) > 12, do: ["…and #{length(mine) - 12} more"], else: [])
    end
  end

  @doc "Rows owed by the manager past OVERDUE that have not woken it yet. Returns {rows, store} (nudged marked and pruned)."
  def take_overdue(v, now) do
    all = list(v, now)
    nudged = (v.store || %{})["nudged"] || %{}

    over =
      Enum.filter(
        all,
        &(&1["owed_by"] == v.root_sid and &1["age_s"] * 1000 > @overdue_ms and !Map.has_key?(nudged, &1["id"]))
      )

    if over == [] do
      {[], v.store}
    else
      keep = MapSet.new(all, & &1["id"])

      nudged =
        Enum.reduce(over, nudged, &Map.put(&2, &1["id"], Text.iso(now)))
        |> Map.filter(fn {k, _} -> MapSet.member?(keep, k) end)

      {over, Map.put(v.store || %{}, "nudged", nudged)}
    end
  end

  @doc "True while a row owed by the manager is past OVERDUE, whether it has woken the manager or not."
  def overdue_open?(v, now) do
    Enum.any?(list(v, now), &(&1["owed_by"] == v.root_sid and &1["age_s"] * 1000 > @overdue_ms))
  end

  # ------------------------------------------------------------ store writers (obligations.ts stored facts)
  # Pure edits of the store map `%{"waits", "needs", "msgs", "nudged"}`; the Root.Server owns and saves it.

  @doc "Empty store."
  def new, do: %{"waits" => %{}, "needs" => %{}, "msgs" => [], "nudged" => %{}}

  defp waits(st), do: Map.new(pairs(st["waits"]))
  defp needs(st), do: Map.new(pairs(st["needs"]))

  @doc "`waiting_on` (spawn / hub_status): replaces `sid`'s list with resolved session ids (`since` kept for old targets)."
  def declare_waiting(st, sid, targets, now) do
    prev = Map.new(waits(st)[sid] || [], &{&1["target"], &1["since"]})

    next =
      targets
      |> Enum.reject(&(&1 == sid))
      |> Enum.uniq()
      |> Enum.map(&%{"target" => &1, "since" => prev[&1] || Text.iso(now)})

    w = if next == [], do: Map.delete(waits(st), sid), else: Map.put(waits(st), sid, next)
    Map.put(st, "waits", w)
  end

  def waiting_on(st, sid), do: Enum.map(waits(st)[sid] || [], & &1["target"])

  @doc "Sessions that declared they wait on `target`."
  def dependents(st, target), do: for({sid, ws} <- waits(st), Enum.any?(ws, &(&1["target"] == target)), do: sid)

  @doc "`target` finished: those waiting on it no longer wait. Returns {who, store}."
  def satisfy(st, target) do
    who = dependents(st, target)

    w =
      Enum.reduce(who, waits(st), fn sid, acc ->
        case Enum.reject(acc[sid], &(&1["target"] == target)) do
          [] -> Map.delete(acc, sid)
          rest -> Map.put(acc, sid, rest)
        end
      end)

    {who, Map.put(st, "waits", w)}
  end

  @doc "A report that needs the manager (blocked, errored for good, aborted, next: manager)."
  def note_needs(st, item, now) do
    n = %{
      "since" => Text.iso(now),
      "reason" => item["reason"],
      "next" => item["next"] == "manager",
      "takeaway" => Text.truncate(to_string(item["takeaway"] || ""), 160),
      "acked_at" => nil
    }

    Map.put(st, "needs", Map.put(needs(st), item["session"], n))
  end

  def clear_needs(st, sid), do: Map.put(st, "needs", Map.delete(needs(st), sid))

  @doc "The manager started a turn: what it was told is now in front of it (messages stay until answered)."
  def ack_manager(st, now) do
    Map.put(
      st,
      "needs",
      Map.new(needs(st), fn {k, n} -> {k, if(n["acked_at"], do: n, else: Map.put(n, "acked_at", Text.iso(now)))} end)
    )
  end

  @doc "`from` messaged the manager: it owes an answer (one per sender, last 30)."
  def note_message(st, from, text, now) do
    m = %{
      "from" => from,
      "at" => Text.iso(now),
      "text" => Text.truncate(String.replace(to_string(text), ~r/\s+/u, " "), 120)
    }

    Map.put(st, "msgs", (((st["msgs"] || []) |> Enum.reject(&(&1["from"] == from))) ++ [m]) |> Enum.take(-30))
  end

  @doc "The manager answered `to` (or acted on it)."
  def answered(st, to), do: st |> Map.put("msgs", Enum.reject(st["msgs"] || [], &(&1["from"] == to))) |> clear_needs(to)

  @doc "`sid` no longer waits on `target` (the manager replied to it or acted on it)."
  def unwait(st, sid, target) do
    case Enum.reject(waits(st)[sid] || [], &(&1["target"] == target)) do
      [] -> Map.put(st, "waits", Map.delete(waits(st), sid))
      ws -> Map.put(st, "waits", Map.put(waits(st), sid, ws))
    end
  end

  @doc "`sid` ended: nothing is owed to or by it."
  def forget(st, sid) do
    st =
      st
      |> Map.put("waits", Map.delete(waits(st), sid))
      |> clear_needs(sid)
      |> Map.put("msgs", Enum.reject(st["msgs"] || [], &(&1["from"] == sid)))

    elem(satisfy(st, sid), 1)
  end

  @doc "Children for `list/2` from session maps (`id status name pending_inputs run`) or `%{\"s\", \"run\"}` pairs."
  def children(kids) do
    Enum.map(kids || [], fn
      %{"s" => _} = c -> Map.put_new(c, "run", %{})
      c -> %{"s" => c, "run" => c["run"] || %{}}
    end)
  end

  def age_text(s) when s < 60, do: "#{max(1, Text.js_round(s))}s"
  def age_text(s) when s < 3600, do: "#{Text.js_round(s / 60)}m"

  def age_text(s) when s < 86400 do
    h = floor(s / 3600)
    m = Text.js_round((s - h * 3600) / 60)
    "#{h}h#{if m != 0, do: "#{m}m", else: ""}"
  end

  def age_text(s), do: "#{floor(s / 86400)}d"
end
