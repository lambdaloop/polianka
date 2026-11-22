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

    asks = Enum.flat_map(v[:asks] || [], &r.("ask", &1["session"] || &1["node"] || root, "lili", &1["id"], &1["created_at"], &1["takeaway"] || ""))

    acts =
      Enum.flat_map(v[:actions_queued] || [], &r.("action", &1["session"], "lili", &1["id"], &1["queued_at"], "#{&1["summary"]} waits for #{&1["behind"]}"))

    kids =
      Enum.flat_map(v.children, fn %{"s" => s, "run" => run} ->
        at = run["sentAt"] || %{}

        sends =
          Enum.flat_map(run["sentTo"] || [], fn tid ->
            t = child(v, tid)

            if t && (t["run"]["active"] || length(t["s"]["pending_inputs"] || []) > 0) do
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
            do: r.("paused", s["id"], "lili", s["id"], s["interrupted"]["since"], "paused mid-turn (#{s["status_reason"] || "paused"})"),
            else: []

        sends ++ paused
      end)

    waits =
      for {sid, ws} <- pairs(st["waits"]), w <- ws, row <- r.("waiting_on", sid, w["target"], w["target"], w["since"], "waits for #{name(v, w["target"])}"), do: row

    needs =
      for {sid, n} <- pairs(st["needs"]), !n["acked_at"],
          row <- r.("report", sid, root, sid, n["since"], "#{n["reason"]}#{if n["next"], do: " (next: manager)", else: ""}: #{n["takeaway"]}"),
          do: row

    msgs = Enum.flat_map(st["msgs"] || [], &r.("message", &1["from"], root, &1["from"], &1["at"], &1["text"]))

    Enum.sort_by(asks ++ acts ++ kids ++ waits ++ needs ++ msgs, & &1["age_s"], :desc)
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
        Enum.map(Enum.take(mine, 12), &"- #{&1["owner_name"]} waits on #{&1["owed_by_name"]} · #{age_text(&1["age_s"])} (#{&1["kind"]} #{&1["ref"]}): #{&1["text"]}") ++
        if(length(mine) > 12, do: ["…and #{length(mine) - 12} more"], else: [])
    end
  end

  @doc "Rows owed by the manager past OVERDUE that have not woken it yet. Returns {rows, store} (nudged marked and pruned)."
  def take_overdue(v, now) do
    all = list(v, now)
    nudged = (v.store || %{})["nudged"] || %{}
    over = Enum.filter(all, &(&1["owed_by"] == v.root_sid and &1["age_s"] * 1000 > @overdue_ms and !Map.has_key?(nudged, &1["id"])))

    if over == [] do
      {[], v.store}
    else
      keep = MapSet.new(all, & &1["id"])
      nudged = Enum.reduce(over, nudged, &Map.put(&2, &1["id"], Text.iso(now))) |> Map.filter(fn {k, _} -> MapSet.member?(keep, k) end)
      {over, Map.put(v.store || %{}, "nudged", nudged)}
    end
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
