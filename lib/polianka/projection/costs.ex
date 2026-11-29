defmodule Polianka.Projection.Costs do
  @moduledoc "Cost accounting reducer: daily deltas and per-node samples from `session.status` events."
  import Polianka.Projection.Util
  alias Polianka.Projection.Db

  def cost_on_status(st, ev, prev_cost) do
    p = ev["payload"]
    node = ev["node"]

    if not is_number(p["cost_usd"]) or node == nil do
      st
    else
      c = p["cost_usd"] / 1
      prev = (prev_cost || 0) / 1
      delta = c - prev
      delta = if delta < -1.0e-9, do: c, else: delta

      st
      |> daily_delta(ev, node, delta)
      |> sample(ev, node, c)
      |> session_sets(p, node)
    end
  end

  defp daily_delta(st, ev, node, delta) do
    day = String.slice(ev["received_at"], 0, 10)

    if abs(delta) > 1.0e-12,
      do:
        Db.upsert(
          st,
          "cost_daily",
          %{"day" => day, "node" => node, "topic" => ev["topic"], "delta_usd" => delta},
          &%{&1 | "delta_usd" => &1["delta_usd"] + delta}
        ),
      else: st
  end

  defp sample(st, ev, node, c) do
    p = ev["payload"]
    at = ev["received_at"]
    tok = if is_number(p["tokens"]), do: p["tokens"]
    last = Map.get(Db.aux(st, :last_cost_sample, %{}), node)
    t_last = parse_iso(last)
    t_now = parse_iso(at)

    row = %{
      "cost_usd" => c,
      "cost_by_model" => jd_if(p["cost_by_model"]),
      "cost_by_purpose" => jd_if(p["cost_by_purpose"]),
      "tokens" => tok
    }

    if last && t_last && t_now && t_now - t_last < 60 do
      Db.update(st, "cost_samples", {node, last}, row)
    else
      st
      |> Db.replace("cost_samples", Map.merge(row, %{"node" => node, "topic" => ev["topic"], "ts" => at}))
      |> Db.update_aux(:last_cost_sample, %{}, fn m -> Map.update(m, node, at, &max(&1, at)) end)
    end
  end

  defp session_sets(st, p, node) do
    tok = if is_number(p["tokens"]), do: p["tokens"]

    sets =
      [{"cost_by_model", p["cost_by_model"]}, {"cost_by_purpose", p["cost_by_purpose"]}, {"tokens", tok && trunc(tok)}]
      |> Enum.reject(fn {_, v} -> v == nil end)
      |> Map.new()

    if sets == %{}, do: st, else: Db.update(st, "sessions", node, sets)
  end
end
