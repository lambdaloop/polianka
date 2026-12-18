defmodule Polianka.TopicNode.Registry do
  @moduledoc """
  The machine's local registry of the topics that live on topic nodes: `$POLIANKA_TOPICS_DIR/index.json`, one object
  `{topic id => {slug, home, cwd}}`. pjcode reads it (bin/polianka, bin/polianka-node through `jq`) to find a topic's
  node without the hub, so `open` still works with the hub down. Written atomically by the migration (B6).
  """
  alias Polianka.Persist.Raw

  @doc "The registry file of `topics_dir`."
  def path(topics_dir), do: Path.join(topics_dir, "index.json")

  @doc ~S|`%{id => %{"slug" =>, "home" =>, "cwd" =>}}` (empty when the file is absent or unreadable).|
  def read(topics_dir) do
    with {:ok, text} <- File.read(path(topics_dir)),
         {:ok, %{} = m} <- JSON.decode(text) do
      m
    else
      _ -> %{}
    end
  end

  @doc "Record where topic `id` lives."
  def put(topics_dir, id, %{} = entry) do
    entry = Map.take(entry, ["slug", "home", "cwd"])
    write(topics_dir, Map.put(read(topics_dir), id, entry))
  end

  @doc """
  Point topic `id`'s entry at `cwd` after its folder moved (pjcode lists topics by folder). Only an existing entry
  changes: `{:ok, :updated | :unchanged | :absent}` or `{:error, reason}`.
  """
  def follow(topics_dir, id, cwd) when is_binary(cwd) and cwd != "" do
    case read(topics_dir) do
      %{^id => %{} = e} ->
        if Path.expand(e["cwd"] || "") == Path.expand(cwd),
          do: {:ok, :unchanged},
          else: with(:ok <- put(topics_dir, id, Map.put(e, "cwd", cwd)), do: {:ok, :updated})

      _ ->
        {:ok, :absent}
    end
  end

  @doc "Forget topic `id` (a rollback)."
  def delete(topics_dir, id), do: write(topics_dir, Map.delete(read(topics_dir), id))

  @doc "`{id, entry}` of the topic with this slug in this folder (either nil: it must be unique), or nil."
  def lookup(topics_dir, slug, cwd) do
    hits =
      for {id, e} <- read(topics_dir), slug in [nil, e["slug"]], cwd in [nil, e["cwd"]], do: {id, e}

    case hits do
      [hit] -> hit
      _ -> nil
    end
  end

  # An empty registry is no file: bin/polianka takes the node route only while the file exists.
  defp write(topics_dir, map) when map_size(map) == 0 do
    case File.rm(path(topics_dir)) do
      r when r in [:ok, {:error, :enoent}] -> :ok
      err -> err
    end
  end

  defp write(topics_dir, map) do
    File.mkdir_p!(topics_dir)
    Raw.write_atomic(:marker, path(topics_dir), JSON.encode!(map))
  end
end
