defmodule Polianka.Topic.TableSync do
  @moduledoc """
  Topic.Server's side of the read tables (`Polianka.Topic.Tables`): folds an event over the projection and commits the
  rows it changed. The tables are the projection's storage (`Polianka.Projection.Store`): the reducers write into the
  state's overlay, `fold/2` commits the overlay to ETS in one write, bumps the table sequence and announces
  `{:folded, seq, tables, keys}` on "topic:<tid>" so LiveViews reload only what the changed tables feed.

  A state whose `tables` is a plain map (unit tests) is folded with
  `Projection.apply/2` and written nowhere.
  """
  alias Polianka.{Counters, Projection}
  alias Polianka.Projection.{Changes, Db, Store}
  alias Polianka.Topic.Tables

  @full_every 100

  @doc "Fold `ev` into `st.proj` and commit the rows it changed. Returns the new projection."
  def fold(st, ev), do: fold(st, ev, true)

  @doc "`finalize?: false` during a restore replay: rollups and topic_ingest wait for `finish_replay/2`."
  def fold(st, ev, finalize?) do
    if Db.store?(st.proj) do
      {proj, changes} = Changes.apply_with_changes(st.proj, ev, finalize?)
      seq = max(st.seq, ev["seq"] || st.seq)
      commit(st.topic, proj, changes, seq)
      if finalize? and rem(seq, @full_every) == 0, do: full_parity(st.topic, proj)
      if ev["type"] == "config.set", do: publish_config(st.topic, proj)
      Projection.clear_overlay(proj)
    else
      st.proj_mod.apply(st.proj, ev)
    end
  end

  @doc "After a replay folded with `finalize?: false`: one full rollup/topic_ingest pass, committed at `seq`."
  def finish_replay(%{tables: %Store{}} = proj, topic, seq) do
    proj = Projection.finalize(proj)
    rows = for {t, m} <- proj.tables.ov, {k, r} <- m, do: {t, k, if(r == :del, do: :delete, else: {:put, r})}
    if rows != [], do: Tables.write(topic, rows, seq)
    Projection.clear_overlay(proj)
  end

  def finish_replay(proj, _topic, _seq), do: proj

  @doc "Make the topic's config overrides (`config.set`) visible to `Polianka.Config.get(key, topic: t)`."
  def publish_config(topic, proj), do: Polianka.Config.put_topic(topic, Projection.config(proj))

  @doc "Commit whatever the overlay of `proj` holds (rows written outside a fold: the restore's message-status backfill)."
  def flush(proj, topic) do
    if Db.store?(proj) do
      rows = for {t, m} <- proj.tables.ov, {k, r} <- m, do: {t, k, if(r == :del, do: :delete, else: {:put, r})}
      if rows != [], do: Tables.write(topic, rows, Tables.seq(topic) || 0)
      Projection.clear_overlay(proj)
    else
      proj
    end
  end

  # one ETS write per event: puts and deletes of every row the reducers touched (`changes` is deduplicated, so a row
  # written twice by one event is read once from the overlay)
  defp commit(topic, proj, changes, seq) do
    rows = for {t, k, op} <- changes, do: {t, k, if(op == :put, do: {:put, Db.get(proj, t, k)}, else: :delete)}
    Tables.write(topic, rows, seq)
    announce(topic, seq, changes)
  end

  @max_keys 50

  # `{:folded, seq, tables, keys}` (keys: `[{table, key}]`, or `:many` past #{@max_keys}).
  defp announce(_topic, _seq, []), do: :ok

  defp announce(topic, seq, changes) do
    if Process.whereis(Polianka.PubSub) do
      tables = changes |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
      keys = if length(changes) > @max_keys, do: :many, else: Enum.map(changes, fn {t, k, _} -> {t, k} end)
      Phoenix.PubSub.broadcast(Polianka.PubSub, "topic:" <> topic, {:folded, seq, tables, keys})
      side_folded(topic, seq, tables, keys)
    end

    :ok
  end

  # the same announcement on the one "table_folds" channel, tagged with the topic: the sidebar and the home page show
  # every topic, so they listen here once instead of subscribing to each "topic:<id>" (which a topic page of its own
  # also holds: a second subscription there would deliver every announcement twice)
  defp side_folded(topic, seq, tables, keys),
    do: Phoenix.PubSub.broadcast(Polianka.PubSub, "table_folds", {:table_folded, topic, seq, tables, keys})

  @doc "After a restore: every reader of the topic reloads (`{:folded, seq, :all, :many}`)."
  def announce_all(topic, seq) do
    if Process.whereis(Polianka.PubSub) do
      Phoenix.PubSub.broadcast(Polianka.PubSub, "topic:" <> topic, {:folded, seq, :all, :many})
      side_folded(topic, seq, :all, :many)
    end

    :ok
  end

  @doc """
  The incremental rollups and ingest against a full `Projection.finalize/1`: `:ok` or `{:mismatch, keys}` (the rows a
  full finalize would still change in `table`). Run every #{@full_every}th fold, counted under `:tables_parity_mismatch`.
  """
  def parity(proj, table) do
    case proj |> Projection.finalize() |> Map.fetch!(:tables) do
      %Store{ov: ov} when map_size(ov) > 0 ->
        keys = for {k, r} <- Map.get(ov, table, %{}), Store.get(%{proj.tables | ov: %{}}, table, k) != r, do: k
        if keys == [], do: :ok, else: {:mismatch, Enum.take(keys, 5)}

      _ ->
        :ok
    end
  end

  defp full_parity(topic, proj) do
    for t <- ~w(sessions topics topic_ingest), {:mismatch, keys} <- [parity(proj, t)] do
      Counters.fallback(:tables_parity_mismatch, {topic, t, keys})
    end

    :ok
  end

  @doc false
  # vsn 3 -> 4: the per-topic rows cache (a pdict ETS registered under {:topic_ets, topic}) is gone
  def drop_rows_cache(topic) do
    case Process.delete(:rows_cache) do
      nil -> :ok
      tab -> try(do: :ets.delete(tab), rescue: (ArgumentError -> :ok))
    end

    Registry.unregister(Polianka.Registry, {:topic_ets, topic})
  end

  @doc false
  # a map projection (checkpoint of vsn <= 3, hot-loaded state): finalize it, move its rows into the table
  def import_map(topic, tid, proj_map) do
    fin = Projection.finalize(proj_map)
    Tables.load(topic, Changes.snapshot(fin))
    %{Projection.new_store(tid) | aux: fin.aux, errors: fin.errors}
  end
end
