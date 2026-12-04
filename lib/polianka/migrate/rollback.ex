defmodule Polianka.Migrate.Rollback do
  @moduledoc """
  Rollback of a window that never reached `done` (before the flip, or after it while no node was used).

  `unwind/3` is what a failed phase and `migrate rollback` call, from the state the catalog row records:
  `exporting` deletes this epoch's export (and supersedes the re-enqueued commands); `flipped` and `smoke` first
  check that every `topic.db` still ends at the head recorded at the drain (nothing was appended, so the live
  store lost nothing), then ONE catalog transaction gives every owner back to `live` together with the window row
  (`rolled_back`), the `:moved` marks go, the registry entries go, the export is deleted and the hub thaws. A
  topic whose `topic.db` moved on is `{:used, ids}`: that is the rollback after use (B6c).
  """
  alias Exqlite.Sqlite3
  alias Polianka.EventStore.Sql
  alias Polianka.Migrate.{Export, Freeze}
  alias Polianka.Persist.Raw
  alias Polianka.Topic.Owner
  alias Polianka.TopicLink.Catalog
  alias Polianka.TopicNode.Registry

  @doc "`:ok`, or `{:error, {:used, ids}}` (nothing changed) for a flipped window whose topics were used."
  def unwind(o, state, heads)

  def unwind(o, "exporting", _heads), do: Export.cleanup(o, o.live.topics())

  def unwind(o, state, heads) when state in ["flipped", "smoke"] do
    topics = o.live.topics()

    case for(t <- topics, head(o, t) != heads[t], do: t) do
      [] -> flip_back(o, topics)
      used -> {:error, {:used, used}}
    end
  end

  def unwind(_o, _state, _heads), do: :ok

  @doc false
  def flip_back(o, topics, used? \\ false) do
    rows = Map.new(topics, &{&1, %{"owner" => "live", "window_epoch" => o.epoch}})
    window = (Catalog.window_get(o.store) || %{}) |> Map.put("state", "rolled_back") |> Map.put("epoch", o.epoch)

    with :ok <- Catalog.put_many(o.store, rows, window) do
      for t <- topics do
        Owner.unmark(t)
        Registry.delete(o.topics_dir, t)
      end

      if used?, do: Enum.each(topics, &put_aside(o, &1)), else: Export.cleanup(o, topics)
      Freeze.thaw(o.store)
    end
  end

  # a topic dir that held a running node is never deleted: it moves to `<id>.used-<epoch>` (and a later window can
  # start again)
  defp put_aside(o, topic) do
    dir = Path.join(o.topics_dir, topic)
    target = "#{dir}.used-#{o.epoch}"
    target = if File.exists?(target), do: "#{target}-#{System.os_time(:second)}", else: target
    if File.dir?(dir), do: Raw.rename(:export, dir, target)
  end

  @doc "The last seq `topic.db` holds, read-only; nil when the file is missing or unreadable."
  def head(o, topic) do
    case Sqlite3.open(Path.join([o.topics_dir, topic, "topic.db"]), mode: :readonly) do
      {:ok, db} ->
        try do
          read_head(db, topic)
        after
          Sqlite3.close(db)
        end

      _ ->
        nil
    end
  end

  defp read_head(db, topic) do
    case Sql.all(db, "SELECT coalesce(max(seq), 0) FROM events WHERE topic = ?1", [topic]) do
      {:ok, [[n]]} -> n
      _ -> nil
    end
  end
end
