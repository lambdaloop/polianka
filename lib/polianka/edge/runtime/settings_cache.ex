defmodule Polianka.Edge.Runtime.SettingsCache do
  @moduledoc """
  The edge's topic settings caches (the `topic_settings` kv row and the project roots file), written off the topic edge.

  The settings themselves live in the state and in the topic log (`topic.settings_changed`); the kv row and the roots
  file are caches the edge reads back after a restart. `put/3` keeps the newest settings in the edge mirror table
  (`{:settings, topic}` -> `{seq, all}`) and starts one flush job per topic. A flush job writes whatever is newest when
  it runs; `flushed/4` (back on the topic edge) starts another when settings changed meanwhile, so writes never land
  out of order and a burst of patches costs one or two writes. Without a mirror table (a bare runtime in a test) the
  write is made inline.
  """
  alias Polianka.Access.Envelope, as: AccessEnvelope
  alias Polianka.Edge.Runtime.Roots
  import Polianka.Edge.Runtime.Mirror, only: [mget: 2, mput: 3]
  require Logger

  @flush_ms 15_000

  @doc "The settings `all` (the whole map) of `topic` changed by `patch`: write the caches soon."
  def put(%{mirror: nil} = st, topic, all, patch) do
    :ok = AccessEnvelope.cache(st.db, topic, all, patch)
    st
  end

  def put(st, topic, all, _patch) do
    seq = System.unique_integer([:monotonic, :positive])
    mput(st.mirror, {:settings, topic}, {seq, all})
    flush(st, topic)
  end

  defp flush(st, topic) do
    {tab, db} = {st.mirror, st.db}
    job = fn -> write_newest(tab, db, topic) end
    Roots.io_then(st, topic, {:settings_flush, topic}, job, @flush_ms, {:settings_flushed, topic})
  end

  # the job: the newest settings of `topic` into both caches. Returns the seq it wrote.
  defp write_newest(tab, db, topic) do
    {seq, all} = mget(tab, {:settings, topic})

    :ok =
      AccessEnvelope.cache(db, topic, all, %{
        "project_roots" => get_in(all, [topic, "project_roots"]),
        "approval_mode" => get_in(all, [topic, "approval_mode"])
      })

    seq
  end

  @doc """
  The settings a topic edge starts with: the topic's kv row (every setting, written by `put/4`) with the roots the
  roots file holds laid over it. Both are caches that survive a restart, so the edge reads them once here (in `init`)
  and the command handlers never read them again.
  """
  def seed(topic, db \\ nil) do
    mine = kv_settings(topic, db)

    case List.wrap(Polianka.ProjectRoots.load(Polianka.ProjectRoots.path())[topic]) do
      [] -> if mine == %{}, do: %{}, else: %{topic => mine}
      roots -> %{topic => Map.put(mine, "project_roots", roots)}
    end
  rescue
    e ->
      Logger.warning("edge runtime: settings of #{topic} not read: #{Exception.message(e)}")
      %{}
  end

  defp kv_settings(_topic, nil), do: %{}

  defp kv_settings(topic, db) do
    case Polianka.EdgeStore.kv_get(db, AccessEnvelope.settings_key(topic)) do
      %{} = m -> m
      _ -> legacy_settings(topic, db)
    end
  end

  # Before the per-topic rows, one kv row `topic_settings` held every topic's settings (`%{topic => settings}`).
  # A topic with no row of its own takes its entry from it, and gets its row written so the legacy row is only
  # read once per topic. A failed write keeps the settings: they are used now and migrated at the next start.
  defp legacy_settings(topic, db) do
    with %{} = all <- Polianka.EdgeStore.kv_get(db, "topic_settings"),
         %{} = mine <- Map.get(all, topic) do
      migrate(topic, db, mine)
      mine
    else
      _ -> %{}
    end
  end

  defp migrate(topic, db, mine) do
    case Polianka.EdgeStore.kv_put(db, AccessEnvelope.settings_key(topic), mine) do
      :ok -> :ok
      other -> Logger.warning("edge runtime: legacy settings of #{topic} not migrated: #{inspect(other, limit: 5)}")
    end
  rescue
    e -> Logger.warning("edge runtime: legacy settings of #{topic} not migrated: #{Exception.message(e)}")
  end

  @doc "A flush job reported: write again when the settings changed since it read them."
  def flushed(st, topic, res) do
    case {res, mget(st.mirror, {:settings, topic})} do
      {{:error, e}, _} ->
        Logger.warning("edge runtime: topic settings cache of #{topic} not written: #{inspect(e, limit: 5)}")
        flush(st, topic)

      {seq, {newest, _}} when is_integer(seq) and newest > seq ->
        flush(st, topic)

      _ ->
        st
    end
  end
end
