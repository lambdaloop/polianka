defmodule Polianka.Projection.Portable do
  @moduledoc """
  A projection hash that survives a move between databases.

  Projection rows keep the `rowid` of the event that produced them (`event_rowid`). A rowid belongs to one SQLite file:
  a topic's own `topic.db` or a hub replica numbers its events differently from `core.db`, so a hash that includes it
  never matches across stores. `hash/1` drops those fields from a `Polianka.Projection.dump/1` first, then hashes the
  canonical JSON (`Polianka.Topic.TablesParity.canonical_json/1`).

  `rowid_fields/0` is the closed list. `test/projection/portable_test.exs` fails when a new rowid-named key appears in
  `lib/polianka/projection` outside it, so a new table column cannot silently break replica parity.
  """
  alias Polianka.Topic.TablesParity

  @rowid_fields ["event_rowid", "_rowid"]

  @doc "The row keys that carry a per-database rowid."
  def rowid_fields, do: @rowid_fields

  @doc "`dump` without the rowid fields (at any depth). Table order and row order are untouched."
  def strip(dump) when is_map(dump), do: Map.new(dump, fn {table, rows} -> {table, strip_term(rows)} end)

  @doc "sha256 (lower hex) of the canonical JSON of the stripped dump."
  def hash(dump) do
    dump |> strip() |> TablesParity.canonical_json() |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)
  end

  defp strip_term(l) when is_list(l), do: Enum.map(l, &strip_term/1)
  defp strip_term(%MapSet{} = s), do: s
  defp strip_term(m) when is_struct(m), do: m

  defp strip_term(m) when is_map(m) do
    m |> Map.reject(fn {k, _} -> to_string(k) in @rowid_fields end) |> Map.new(fn {k, v} -> {k, strip_term(v)} end)
  end

  defp strip_term(other), do: other
end
