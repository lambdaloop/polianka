defmodule Polianka.Topic.TableSync do
  @moduledoc """
  Topic.Server's side of the read tables (`Polianka.Topic.Tables`): folds an event and writes the rows it changed.
  Behind the per-topic flag `:read_tables` (default off). The table is a shadow of the projection map: readers keep
  using the map until `:ets_reads` is on. A failure here is counted and marks the tables not ready, it never fails the fold.
  """
  alias Polianka.{Counters, Flags, Projection}
  alias Polianka.Projection.{Changes, Db}
  alias Polianka.Topic.Tables

  @full_every 100

  @doc "Is the shadow on for this Topic.Server state?"
  def enabled?(%{topic: topic, proj_mod: Projection}), do: Flags.on?(topic, :read_tables)
  def enabled?(_), do: false

  @doc "Fold `ev` into `st.proj` and keep the tables in step. Returns the new projection."
  def fold(st, ev) do
    if enabled?(st) do
      {proj, changes} = Changes.apply_with_changes(st.proj, ev)
      seq = max(st.seq, ev["seq"] || st.seq)
      sync(st.topic, proj, changes, seq)
      if rem(seq, @full_every) == 0, do: full_parity(st.topic, proj)
      proj
    else
      st.proj_mod.apply(st.proj, ev)
    end
  end

  @doc """
  Reader side (`Topic.rows/slim_rows/row`): with the per-topic flag `:ets_reads` on and the tables ready, the answer
  comes from ETS without a call into Topic.Server. `:miss` means use the process (flag off, not ready, other table).
  """
  def read(topic, msg) do
    if Flags.on?(topic, :ets_reads), do: lookup(topic, msg), else: :miss
  end

  defp lookup(topic, {:rows, t}), do: Tables.rows(topic, t)
  defp lookup(topic, {:rows, t, :slim}), do: Tables.slim_rows(topic, t)
  defp lookup(topic, {:row, t, k}), do: Tables.row(topic, t, k)
  defp lookup(_, _), do: :miss

  @doc "Topic.Server (re)started: readers fall back to the process until the next snapshot."
  def restarted(%{topic: topic} = st) do
    Tables.unready(topic)
    st
  end

  @doc "After restore: write the first snapshot when the shadow is on."
  def settled(st) do
    if enabled?(st) and not Tables.ready?(st.topic), do: snapshot(st.topic, st.proj, st.seq)
    st
  end

  defp sync(topic, proj, changes, seq) do
    if Tables.ready?(topic) do
      rows = for {t, k, op} <- changes, do: {t, k, if(op == :put, do: {:put, row(proj, t, k)}, else: :delete)}
      Tables.write(topic, rows, seq)
      announce(topic, seq, changes)
    else
      snapshot(topic, proj, seq)
    end
  rescue
    e ->
      Counters.crash(:table_sync, {topic, Exception.message(e)})
      Tables.unready(topic)
  end

  @max_keys 50

  # `{:folded, seq, tables, keys}` on "topic:<tid>" (keys: `[{table, key}]`, or `:many` past #{@max_keys}); LiveViews
  # reload only what the changed tables feed. `{:events, evs}` from Topic.Server stays for one release.
  defp announce(_topic, _seq, []), do: :ok

  defp announce(topic, seq, changes) do
    if Process.whereis(Polianka.PubSub) do
      tables = changes |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
      keys = if length(changes) > @max_keys, do: :many, else: Enum.map(changes, fn {t, k, _} -> {t, k} end)
      Phoenix.PubSub.broadcast(Polianka.PubSub, "topic:" <> topic, {:folded, seq, tables, keys})
    end

    :ok
  end

  defp snapshot(topic, proj, seq) do
    Tables.rebuild(topic, Changes.snapshot(proj), seq)
    msg = {:folded, seq, :all, :many}
    if Process.whereis(Polianka.PubSub), do: Phoenix.PubSub.broadcast(Polianka.PubSub, "topic:" <> topic, msg)
  rescue
    e -> Counters.crash(:table_sync, {topic, Exception.message(e)})
  end

  defp row(proj, t, k), do: proj |> Db.get(t, k) |> Map.delete("_rowid")

  @doc """
  Compare the tables with the projection map for `table`: `:ok`, `:skip` (not ready) or `{:mismatch, keys}`.
  Run on 1 read in 20 by `sample/2`; a mismatch is counted under `:tables_parity_mismatch`.
  """
  def parity(topic, proj, table) do
    case Tables.rows(topic, table) do
      {:ok, got} ->
        want = Projection.rows(proj, table)
        if want == got, do: :ok, else: {:mismatch, diff_keys(want, got)}

      _ ->
        :skip
    end
  end

  defp diff_keys(want, got), do: (want -- got ++ got -- want) |> Enum.map(&(&1["id"] || &1["topic"] || &1["node"])) |> Enum.uniq() |> Enum.take(5)

  # every 100th fold: the incremental rollups/ingest against a full `Projection.finalize/1`
  defp full_parity(topic, proj) do
    for t <- ~w(sessions topics topic_ingest), {:mismatch, keys} <- [parity(topic, proj, t)] do
      Counters.fallback(:tables_parity_mismatch, {topic, t, keys})
    end

    :ok
  end

  @doc "1 in 20 table reads: check the tables against the map and count a mismatch."
  def sample(st, table) do
    if enabled?(st) and :rand.uniform(20) == 1 do
      case parity(st.topic, st.proj, table) do
        {:mismatch, keys} -> Counters.fallback(:tables_parity_mismatch, {st.topic, table, keys})
        _ -> :ok
      end
    end

    :ok
  end
end
