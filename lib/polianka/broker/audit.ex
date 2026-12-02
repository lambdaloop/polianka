defmodule Polianka.Broker.Audit do
  @moduledoc """
  The audit payloads the broker emits: the `broker.ran` row fields beyond the basics and the
  `approval.delegated` row written on every decision with the safeguard record (what ran before the
  command: backup refs, the dry run summary, what a delete measured).

  The `approval.delegated` row carries `"kind" => "broker_safeguard"` and the request id under
  `"broker"`, never an `"ask"` key, so the core ask reducer ignores it.
  """

  @doc "The `broker.ran` audit row: who asked, who approved, why, and for a delete what it removed (no trash, no undo)."
  def ran_payload(id, rec, res) do
    base = %{
      id: id,
      session: rec["session"],
      topic: rec["topic"],
      class: rec["class"],
      asker: rec["session"],
      approver: rec["approver"],
      reason: rec["reason"],
      exit: res.exit,
      ms: res.ms,
      output_sha256: :crypto.hash(:sha256, res.output_tail || "") |> Base.encode16(case: :lower)
    }

    base = Map.merge(base, ran_extra(rec, res))

    case res[:deleted] do
      nil ->
        base

      del ->
        Map.merge(base, %{
          deleted: del,
          bytes: Enum.sum(for d <- del, do: d.size),
          files: Enum.sum(for d <- del, do: d.files)
        })
    end
  end

  @doc "Extra `broker.ran` fields: the command, the paths and the safeguard record."
  def ran_extra(rec, res) do
    %{argv: rec["argv"], cwd: rec["cwd"], paths: rec["paths"], safeguard: safeguard(rec, res)}
  end

  @doc "The safeguard record of a finished or denied request."
  def safeguard(rec, res \\ %{}) do
    %{}
    |> put("backups", get_in(rec, ["safeguard", "backups"]))
    |> put("error", get_in(rec, ["safeguard", "error"]))
    |> put("measured", measured(res[:deleted]))
    |> put("dry_run", dry_run(rec["preview"]))
    |> put("floor", get_in(rec, ["preview", "floor"]))
    |> put("regenerable", rec["regenerable"])
  end

  @doc "The `approval.delegated` payload for a decision, `nil` for a standing grant (no decision was made)."
  def delegated(rec, outcome, res \\ %{})
  def delegated(%{"approver" => "grant"}, _outcome, _res), do: nil

  def delegated(rec, outcome, res) do
    %{
      kind: "broker_safeguard",
      broker: rec["id"],
      session: rec["session"],
      topic: rec["topic"],
      class: rec["class"],
      actor: rec["approver"],
      outcome: outcome,
      summary: summary(rec, outcome),
      safeguard: safeguard(rec, res)
    }
  end

  defp summary(rec, outcome) do
    what = String.slice(Enum.join(rec["argv"] || [], " "), 0, 160)
    "#{outcome}: #{what}"
  end

  defp measured(nil), do: nil

  defp measured(del),
    do: %{"bytes" => Enum.sum(for(d <- del, do: d.size)), "files" => Enum.sum(for(d <- del, do: d.files))}

  defp dry_run(%{"upload" => up}) when is_map(up), do: Map.take(up, ["dest", "size", "files", "note"])
  defp dry_run(_), do: nil

  defp put(map, _key, nil), do: map
  defp put(map, _key, m) when m == %{}, do: map
  defp put(map, key, v), do: Map.put(map, key, v)
end
