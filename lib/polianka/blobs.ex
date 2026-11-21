defmodule Polianka.Blobs do
  @moduledoc """
  Content-addressed blob files beside the database (§6.2-6.3):
  `<blobs_dir>/<ab>/<cdef...>` where `abcdef...` is the sha256 hex of the original
  bytes; the file holds the zstd-compressed bytes. The index row (size, stored size,
  mime, origin) lives in core.db `blobs`, written through the store's group commit.

  Hashing, compression and the file write run in the caller's process; only the index
  insert goes to the store. Writes go to a temp file and are renamed into place, so a
  reader never sees a partial blob.
  """
  alias Polianka.EventStore

  @doc "Store `bytes`. Options: `store` (default `Polianka.EventStore`), `dir`, `mime`, `origin`, `created_at`."
  def put(bytes, opts \\ []) when is_binary(bytes) do
    sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    put_hashed(sha, bytes, opts)
  end

  @doc false
  def put_hashed(sha, bytes, opts) do
    store = opts[:store] || EventStore

    with {:ok, dir} <- dir(store, opts) do
      path = path(dir, sha)

      stored =
        case File.stat(path) do
          {:ok, %{size: n}} ->
            {:ok, n}

          _ ->
            z = EventStore.zstd(bytes)
            File.mkdir_p!(Path.dirname(path))
            tmp = path <> ".tmp#{System.unique_integer([:positive])}"

            with :ok <- File.write(tmp, z), :ok <- File.rename(tmp, path) do
              {:ok, byte_size(z)}
            else
              e -> File.rm(tmp); e
            end
        end

      with {:ok, n} <- stored,
           :ok <-
             EventStore.blob_index(store, %{
               sha256: sha,
               bytes: byte_size(bytes),
               stored_bytes: n,
               mime: opts[:mime],
               origin: opts[:origin] || "elixir",
               created_at: opts[:created_at]
             }) do
        {:ok, sha}
      end
    end
  end

  @doc "Read a blob's original bytes."
  def get(sha, opts \\ []) do
    with {:ok, dir} <- dir(opts[:store] || EventStore, opts),
         {:ok, z} <- File.read(path(dir, sha)) do
      {:ok, EventStore.unzstd(z)}
    end
  end

  def exists?(sha, opts \\ []) do
    case dir(opts[:store] || EventStore, opts) do
      {:ok, dir} -> File.exists?(path(dir, sha))
      _ -> false
    end
  end

  def path(dir, <<a::binary-size(2), rest::binary>>), do: Path.join([dir, a, rest])

  defp dir(store, opts) do
    case opts[:dir] do
      nil ->
        case EventStore.info(store) do
          %{blobs_dir: d} -> {:ok, d}
          e -> e
        end

      d ->
        {:ok, d}
    end
  end
end
