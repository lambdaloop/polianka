defmodule PoliankaWeb.Folded do
  @moduledoc """
  Pages reload table-derived state on `{:folded, seq, tables, keys}` (announced by Topic.TableSync) instead of
  on every `{:events, _}`, when the topic's read tables are live (flags :read_tables and :ets_reads).
  Events-based parts (feed, transcript) stay on `{:events, _}`.
  """
  alias Polianka.Flags
  alias Polianka.Topic.Tables

  @doc "True when this topic's pages should be driven by `{:folded, ...}`."
  def live?(tid) when is_binary(tid),
    do: Flags.on?(tid, :read_tables) and Flags.on?(tid, :ets_reads) and Tables.ready?(tid)

  def live?(_), do: false

  @doc "True when a folded announcement touched any of `wanted` (`:all` touches everything)."
  def touches?(:all, _wanted), do: true
  def touches?(tables, wanted) when is_list(tables), do: Enum.any?(tables, &(&1 in wanted))
  def touches?(_, _), do: true

  @doc """
  Key-level check: true when a changed `{table, key}` is in `wanted`. `scope` (`%{table => key}`) narrows a
  table to the one key the page shows. `:all` and `:many` announcements touch everything.
  """
  def touches_keys?(tables, keys, wanted, scope \\ %{})
  def touches_keys?(:all, _keys, _wanted, _scope), do: true
  def touches_keys?(_tables, :many, wanted, _scope) when is_list(wanted), do: true

  def touches_keys?(_tables, keys, wanted, scope) when is_list(keys) do
    Enum.any?(keys, fn {t, k} -> t in wanted and key_in_scope?(Map.fetch(scope, t), k) end)
  end

  def touches_keys?(_, _, _, _), do: true

  defp key_in_scope?(:error, _k), do: true
  defp key_in_scope?({:ok, want}, k), do: to_string(hd(k_parts(k))) == to_string(want)

  defp k_parts(k) when is_tuple(k), do: Tuple.to_list(k)
  defp k_parts(k), do: [k]
end
