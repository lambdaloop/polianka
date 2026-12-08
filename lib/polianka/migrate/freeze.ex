defmodule Polianka.Migrate.Freeze do
  @moduledoc """
  The global server-side freeze of a past migration window (only `restore/1` still runs, at boot). While frozen the hub node refuses every start path
  (`Owner.local?/1` is false for all topics) but still lets stops and closes run and still takes the events those
  closes write. `seal/1` (after the drain) makes the topic writer refuse writes too.

  The catalog window row is written BEFORE the in-memory record changes, so a hub that restarts mid-window
  rebuilds the same freeze in `restore/1` (a child of the core tree runs it at boot).
  """
  require Logger

  alias Polianka.Topic.Owner
  alias Polianka.TopicLink.{Catalog, Inbox}

  @active ~w(frozen closing draining exporting flipped smoke rolling_back)

  @doc "Freeze every topic and stop the inbox clock. `row` is the window row to record, `state` its state."
  def freeze(store, epoch, row \\ %{}, state \\ "frozen") do
    since = row["since_ms"] || System.os_time(:millisecond)

    with :ok <- Catalog.window_put(store, Map.merge(row, %{"state" => state, "epoch" => epoch, "since_ms" => since})) do
      Owner.freeze_all(epoch, since)
      Inbox.pause(store)
      :ok
    end
  end

  @doc "Make the writer refuse writes (after the drain); recorded in the window row first."
  def seal(store) do
    row = Catalog.window_get(store) || %{}

    with :ok <- Catalog.window_put(store, row |> Map.put("sealed", true) |> Map.put_new("state", "draining")) do
      Owner.seal_all()
      :ok
    end
  end

  @doc "Lift the freeze and start the inbox clock again. The caller writes the final window state."
  def thaw(store) do
    Owner.thaw_all()
    Inbox.resume(store)
    :ok
  end

  @doc """
  Rebuild the in-memory state from the catalog after a restart: the window record while a window is open, and a
  `:moved` mark for every topic whose owner row says `topic_node`.
  """
  def restore(store \\ Polianka.EventStore) do
    row = Catalog.window_get(store)

    if is_map(row) and row["state"] in @active and is_integer(row["epoch"]) do
      Owner.freeze_all(row["epoch"], row["since_ms"] || System.os_time(:millisecond))
      if row["sealed"] == true, do: Owner.seal_all()
    end

    for {topic, %{"owner" => "topic_node"}} <- Catalog.all(store), do: Owner.mark(topic, :moved)
    :ok
  rescue
    e ->
      Logger.error("migration restore failed: #{Exception.message(e)}")
      {:error, e}
  end
end
