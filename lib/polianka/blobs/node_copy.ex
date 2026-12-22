defmodule Polianka.Blobs.NodeCopy do
  @moduledoc """
  Blobs a topic node kept in its own store (`<topics_dir>/<topic>/blobs`) that the hub store lacks.

  A node hands each blob it stores to the hub over its link, but blobs from before that path existed, or from a
  link that was down or refused them, stay only in the node. A machine serving pages reads the hub store, so
  `find/3` copies one on first read and `backfill/2` copies them all (a low-priority boot job).
  """
  require Logger

  alias Polianka.Blobs

  @hex ~r/\A[0-9a-f]{64}\z/

  @doc "The bytes of `sha` from any topic node's store, copied into the hub `store`; nil when no node has it."
  @spec find(String.t(), String.t() | nil, term) :: {:ok, binary} | nil
  def find(sha, topics_dir, store) do
    with true <- is_binary(topics_dir) and Regex.match?(@hex, sha),
         {:ok, names} <- File.ls(topics_dir),
         {:ok, bytes} <- Enum.find_value(names, &node_blob(Path.join([topics_dir, &1, "blobs"]), sha)),
         {:ok, _} <- Blobs.put(bytes, store: store, origin: "topic_node") do
      {:ok, bytes}
    else
      _ -> nil
    end
  rescue
    e ->
      Logger.warning("blob #{sha}: topic node copy failed: #{Exception.message(e)}")
      nil
  end

  @doc """
  Copy every blob of every topic node's store that the hub `store` lacks. Returns counts
  `%{copied, present, failed}`; a failure is logged and counted, never raised.
  """
  @spec backfill(String.t() | nil, term) :: %{copied: integer, present: integer, failed: integer}
  def backfill(topics_dir, store) do
    zero = %{copied: 0, present: 0, failed: 0}

    case is_binary(topics_dir) && File.ls(topics_dir) do
      {:ok, names} ->
        Enum.reduce(names, zero, fn n, acc -> node_backfill(Path.join([topics_dir, n, "blobs"]), store, acc) end)

      _ ->
        zero
    end
  end

  @doc false
  def backfill_boot do
    Process.flag(:priority, :low)

    case Application.get_env(:polianka, :blob_backfill, true) && Polianka.Machine.Pages.topics_dir() do
      dir when is_binary(dir) ->
        r = backfill(dir, Polianka.Config.get(:test_blob_store))
        if r.copied + r.failed > 0, do: Logger.warning("blob backfill from topic nodes: #{inspect(r)}")
        r

      _ ->
        :skip
    end
  end

  defp node_backfill(dir, store, acc) do
    dir |> shas() |> Enum.reduce(acc, &one(dir, &1, store, &2))
  end

  defp one(dir, sha, store, acc) do
    cond do
      Blobs.exists?(sha, store: store) ->
        %{acc | present: acc.present + 1}

      match?({:ok, _}, copy(dir, sha, store)) ->
        %{acc | copied: acc.copied + 1}

      true ->
        Logger.warning("blob backfill: #{sha} in #{dir} not copied")
        %{acc | failed: acc.failed + 1}
    end
  end

  defp copy(dir, sha, store) do
    with {:ok, bytes} <- node_blob(dir, sha), do: Blobs.put(bytes, store: store, origin: "topic_node")
  rescue
    e -> {:error, Exception.message(e)}
  end

  # <dir>/<ab>/<62 hex>: the hashes a node store holds
  defp shas(dir) do
    case File.ls(dir) do
      {:ok, subs} ->
        for a <- subs,
            String.length(a) == 2,
            {:ok, files} <- [File.ls(Path.join(dir, a))],
            f <- files,
            sha = a <> f,
            Regex.match?(@hex, sha),
            do: sha

      _ ->
        []
    end
  end

  defp node_blob(dir, sha) do
    with true <- File.dir?(dir) and Blobs.exists?(sha, dir: dir),
         {:ok, bytes} <- Blobs.get(sha, dir: dir),
         true <- Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) == sha do
      {:ok, bytes}
    else
      _ -> nil
    end
  end
end
