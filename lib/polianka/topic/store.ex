defmodule Polianka.Topic.Store do
  @moduledoc """
  Where one topic's events live (the store port, plan B2). The default is the shared core store
  (`Topic.store_name()`); a topic whose events moved to its own `topic.db` is registered with
  `put_file/2` and every per-topic read and write resolves through `name/1`.

  Nothing registers a file store until a topic node boots one (B3), so this is inert on the live hub:
  `name/1` returns `Topic.store_name()` for every topic.
  """
  alias Polianka.Topic
  alias Polianka.Topic.Stores

  @schema_version 1

  @doc "Version written to a topic.db `meta` row; a node refuses a newer file (failure-audit S4)."
  def schema_version, do: @schema_version

  @doc "The store name to hand to `EventStore` calls for `topic`."
  def name(topic) when is_binary(topic) do
    case :persistent_term.get(key(topic), nil) do
      nil -> Topic.store_name()
      name -> name
    end
  end

  def name(_), do: Topic.store_name()

  @doc "True when `topic` reads and writes its own file."
  def file?(topic) when is_binary(topic), do: :persistent_term.get(key(topic), nil) != nil
  def file?(_), do: false

  @doc "Route `topic` to the store process `store_name`."
  def put_file(topic, store_name) when is_binary(topic) and not is_nil(store_name) do
    :persistent_term.put(key(topic), store_name)
    :ok
  end

  @doc "Route `topic` back to the core store."
  def put_core(topic) when is_binary(topic) do
    :persistent_term.erase(key(topic))
    :ok
  end

  @doc "Path of the topic file under an export or node data directory."
  def topic_db_path(dir, topic), do: Path.join([dir, "topics", topic, "topic.db"])

  @doc """
  Start an `EventStore` on `<dir>/topics/<topic>/topic.db` and route the topic to it.
  `{:ok, store_name}` or `{:error, reason}`; `{:error, :stores_not_started}` when the supervisor is absent.
  """
  def open_file(topic, dir, opts \\ []) when is_binary(topic) do
    via = Stores.via(topic)
    path = topic_db_path(dir, topic)

    store_opts =
      Keyword.merge(
        [
          path: path,
          name: via,
          segment_ms: nil,
          disk_ms: nil,
          backup_hour: nil,
          blobs_dir: Path.join([dir, "topics", topic, "blobs"])
        ],
        opts
      )

    with {:ok, _pid} <- Stores.start(store_opts),
         :ok <- put_file(topic, via) do
      {:ok, via}
    end
  end

  @doc "Stop a file store and route the topic back to the core store."
  def close_file(topic) when is_binary(topic) do
    put_core(topic)
    Stores.stop(topic)
  end

  defp key(topic), do: {__MODULE__, :file, topic}
end
