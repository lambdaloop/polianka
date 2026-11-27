defmodule PoliankaWeb.ReportLive.Model.Util do
  @moduledoc """
  Small shared readers for the report model (tolerant key lookup and ledger text).
  """

  # ---- utils

  def items(b), do: if(is_list(b["items"]), do: b["items"], else: [])

  def int(v) when is_integer(v), do: v
  def int(_), do: 0

  # ledger fields and agent-written blocks sometimes hold maps or lists: take their text, never crash the page
  def one(v) do
    case Polianka.Boundary.Ledger.parse_text(v) do
      {:ok, ""} ->
        nil

      {:ok, s} ->
        case Polianka.ContextRef.strip(s) do
          "" -> nil
          t -> t
        end

      {:error, why} ->
        Polianka.Boundary.rejected(:ledger_text, v, why)
        nil
    end
  end

  def get(m, k) when is_map(m), do: Map.get(m, k, Map.get(m, Atom.to_string(k)))
  def get(_, _), do: nil
end
