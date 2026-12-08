defmodule PoliankaWeb.Read.PagesA do
  @moduledoc """
  Reads for the audit page: audit rows of a topic with decoded why/undo and node names.
  Port of the hub's `routes.py _audit_rows`. The loader goes through `PoliankaWeb.HomeLive.Pages.read(:table, ...)`
  (bounded, fakeable in tests); the shaping function is pure over projection rows.
  """
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.HomeLive.Pages

  @doc "Audit rows for a topic, newest first (row 20)."
  def audit(tid) do
    with {:ok, rows} <- tbl(tid, "audit_rows"),
         {:ok, ss} <- tbl(tid, "sessions"),
         do: {:ok, audit_view(rows, names(ss))}
  end

  defp tbl(tid, t) do
    case Pages.read(:table, [tid, t]) do
      {:ok, l} when is_list(l) -> {:ok, Enum.filter(l, &(row_topic(&1) in [nil, tid]))}
      {:ok, _} -> {:ok, []}
      err -> err
    end
  end

  defp row_topic(r), do: Data.g(r, :topic)

  @doc "Audit rows newest first with decoded why/undo and node names."
  def audit_view(rows, names \\ %{}) do
    rows
    |> Enum.map(&strmap/1)
    |> Enum.map(
      &(&1
        |> Map.put("why", dec(&1["why"]) || &1["why"])
        |> Map.put("undo", dec(&1["undo"]))
        |> Map.put("node_name", names[&1["node"]]))
    )
    |> Enum.sort_by(&to_int(&1["event_rowid"]), :desc)
  end

  @doc "Undo button label for an audit row (audit.html)."
  def undo_label(%{"op" => "revert_commit", "args" => a}), do: "Undo (revert #{short(a["sha"])})"
  def undo_label(_), do: "Undo"

  def short(nil), do: ""
  def short(s), do: String.slice(to_string(s), 0, 8)

  defp names(ss), do: Map.new(ss, &{Data.g(&1, :id), Data.g(&1, :name)})

  defp strmap(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp dec(v) when is_binary(v),
    do:
      (case JSON.decode(v) do
         {:ok, x} -> x
         _ -> nil
       end)

  defp dec(v), do: v

  defp to_int(v) when is_integer(v), do: v

  defp to_int(v) when is_binary(v),
    do:
      (case Integer.parse(v) do
         {n, _} -> n
         _ -> 0
       end)

  defp to_int(_), do: 0
end
