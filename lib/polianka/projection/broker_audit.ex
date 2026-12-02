defmodule Polianka.Projection.BrokerAudit do
  @moduledoc """
  Audit rows for the access broker: every command it ran (`broker.ran`) and every decision with its
  safeguard record (`approval.delegated` with `kind` `broker_safeguard`) becomes a read-only row of the
  topic's activity log (`/t/:tid/audit`). No undo: the broker never trashes anything.
  """
  alias Polianka.Projection.Core

  @doc "`broker.ran`: when, class, what, size, asker, approver, reason and exit of one run."
  def broker_ran(st, ev) do
    p = ev["payload"]

    Core.audit(st, ev, %{
      "node" => ev["node"],
      "kind" => "broker:" <> to_string(p["class"]),
      "actor" => to_string(p["approver"]),
      "takeaway" => take(p),
      "why" => why(p),
      "undo" => nil
    })
  end

  @doc "`approval.delegated` of a broker decision: the safeguard that ran, one row per decision."
  def delegated(st, %{"payload" => %{"kind" => "broker_safeguard"} = p} = ev) do
    Core.audit(st, ev, %{
      "node" => ev["node"],
      "kind" => "broker_decision",
      "actor" => to_string(p["actor"]),
      "takeaway" => p["summary"] || "broker decision",
      "why" => safeguard_text(p["safeguard"]),
      "undo" => nil
    })
  end

  def delegated(st, _ev), do: st

  defp take(p) do
    what = what(p)
    size = size(p)
    exit = if p["exit"] == nil, do: "not run", else: "exit #{p["exit"]}"
    [p["class"], what, size, exit] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" \u00b7 ")
  end

  defp what(%{"class" => "data_delete", "paths" => [_ | _] = paths}), do: Enum.join(paths, ", ")
  defp what(%{"argv" => [_ | _] = argv}), do: String.slice(Enum.join(argv, " "), 0, 200)
  defp what(_), do: nil

  defp size(%{"bytes" => b, "files" => f}) when is_integer(b), do: "#{human(b)}, #{f} files"
  defp size(_), do: nil

  defp human(n) do
    cond do
      n >= 1_073_741_824 -> "#{Float.round(n / 1_073_741_824, 1)} GB"
      n >= 1_048_576 -> "#{Float.round(n / 1_048_576, 1)} MB"
      n >= 1024 -> "#{Float.round(n / 1024, 1)} KB"
      true -> "#{n} B"
    end
  end

  defp why(p) do
    [
      "asker #{p["asker"]}",
      "approver #{p["approver"]}",
      p["reason"] && "why: #{p["reason"]}",
      safeguard_text(p["safeguard"])
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("; ")
  end

  defp safeguard_text(sg) when is_map(sg) and map_size(sg) > 0 do
    sg
    |> Enum.sort()
    |> Enum.map_join("; ", fn {k, v} -> "#{k}: #{short(v)}" end)
  end

  defp safeguard_text(_), do: nil

  defp short(v) when is_binary(v), do: v
  defp short(v), do: v |> inspect(limit: 8, printable_limit: 120) |> String.slice(0, 300)
end
