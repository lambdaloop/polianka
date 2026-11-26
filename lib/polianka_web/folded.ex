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
end
