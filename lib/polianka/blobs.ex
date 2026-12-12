defmodule Polianka.Blobs do
  @moduledoc """
  Content-addressed blob files beside the database (§6.2-6.3):
  `<blobs_dir>/<ab>/<cdef...>` where `abcdef...` is the sha256 hex of the original
  bytes; the file holds the zstd-compressed bytes. The index row (size, stored size,
  mime, origin) lives in core.db `blobs`, written through the store's group commit.

  Hashing, compression and the file write run in the caller's process; only the index
  insert goes to the store. Writes go to a temp file that is fsynced, renamed into place
  and the directory fsynced, so a reader never sees a partial blob and a crash never
  leaves an indexed blob whose file is lost.
  """
  alias Polianka.{Blobs.Derive.Warm, EventStore}
  alias Polianka.EventStore.Fsync
  alias Polianka.Persist.Raw

  @doc "Store `bytes`. Options: `store` (default `Polianka.EventStore`), `dir`, `mime`, `origin`, `created_at`."
  def put(bytes, opts \\ []) when is_binary(bytes) do
    sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    put_hashed(sha, bytes, opts)
  end

  defp store_new(path, bytes, opts) do
    z = EventStore.zstd(bytes)
    with :ok <- write(path, z, opts[:dir_sync]), do: {:ok, byte_size(z)}
  end

  # false when the file vanished meanwhile (the GC took it): the caller writes it again
  defp refresh(path) do
    Polianka.Persist.Raw.touch!(:blob, path)
    true
  rescue
    File.Error -> false
  end

  @doc false
  def put_hashed(sha, bytes, opts) do
    store = opts[:store] || EventStore

    with {:ok, dir} <- dir(store, opts) do
      path = path(dir, sha)

      stored =
        case File.stat(path) do
          {:ok, %{size: n}} ->
            # a re-upload makes the blob fresh again: the GC's age guard reads this mtime
            if refresh(path), do: {:ok, n}, else: store_new(path, bytes, opts)

          _ ->
            store_new(path, bytes, opts)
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
             }),
           :ok <- Warm.note(sha, opts[:mime], store) do
        {:ok, sha}
      end
    end
  end

  # tmp + fsync + rename (+ fsync of the directory). `dir_sync: :defer` skips the
  # directory fsync; the caller (the importer) syncs every touched directory once at
  # the end with `Polianka.EventStore.Fsync.sync_dir/1`.
  defp write(path, z, :defer) do
    dir = Path.dirname(path)
    tmp = path <> ".tmp#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(dir),
         :ok <- Raw.write_sync(:blob, tmp, z),
         :ok <- Raw.rename(:blob, tmp, path) do
      :ok
    else
      e ->
        File.rm(tmp)
        e
    end
  end

  defp write(path, z, _), do: Raw.write_atomic(:blob, path, z)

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

  @doc """
  Streaming put (ext blob uploads, ws.py blobs.write_chunk): `open_stream/2` starts a temp file
  in the blobs dir, `write_stream/2` hashes and zstd-compresses each chunk straight to it, and
  `close_stream/3` checks the sha256 and renames the file into place (index row written), so a
  large upload is never held in memory. `abort_stream/1` drops the temp file.
  """
  def open_stream(sha, opts \\ []) do
    with {:ok, dir} <- dir(opts[:store] || EventStore, opts),
         tmp = Path.join([dir, ".incoming", "#{sha}.#{System.unique_integer([:positive])}"]),
         :ok <- File.mkdir_p(Path.dirname(tmp)),
         {:ok, fd} <- Raw.open_write(:blob, tmp),
         {:ok, z} <- :zstd.context(:compress) do
      {:ok,
       %{sha: sha, dir: dir, tmp: tmp, fd: fd, z: z, h: :crypto.hash_init(:sha256), bytes: 0, stored: 0, head: <<>>}}
    end
  end

  def write_stream(w, data) do
    out = w.z |> compress_chunk(data, []) |> IO.iodata_to_binary()

    with :ok <- :file.write(w.fd, out) do
      head =
        if byte_size(w.head) < 512,
          do: binary_part(w.head <> data, 0, min(512, byte_size(w.head) + byte_size(data))),
          else: w.head

      {:ok,
       %{
         w
         | h: :crypto.hash_update(w.h, data),
           bytes: w.bytes + byte_size(data),
           stored: w.stored + byte_size(out),
           head: head
       }}
    end
  end

  # zstd answers `{:continue, rest, out}` while the output buffer fills before the input is consumed (any chunk over
  # a few hundred KB): keep feeding the rest, or the tail of a large chunk would be dropped or crash the writer
  defp compress_chunk(z, data, acc) do
    case :zstd.stream(z, data) do
      {:continue, rest, o} -> compress_chunk(z, rest, [acc, o])
      {_, o} -> [acc, o]
    end
  end

  defp finish_chunk(z, acc) do
    case :zstd.finish(z, <<>>) do
      {:continue, _rest, o} -> finish_chunk(z, [acc, o])
      {_, o} -> [acc, o]
    end
  end

  def close_stream(w, mime, opts \\ []) do
    out = w.z |> finish_chunk([]) |> IO.iodata_to_binary()
    sha = :crypto.hash_final(w.h) |> Base.encode16(case: :lower)

    with :ok <- :file.write(w.fd, out),
         :ok <- :file.sync(w.fd),
         :ok <- :file.close(w.fd),
         true <- sha == w.sha || {:error, :sha_mismatch},
         path = path(w.dir, sha),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- Raw.rename(:blob, w.tmp, path),
         _ <- Fsync.sync_dir(Path.dirname(path)),
         mime = if(is_function(mime, 1), do: mime.(w.head), else: mime),
         :ok <-
           EventStore.blob_index(opts[:store] || EventStore, %{
             sha256: sha,
             bytes: w.bytes,
             stored_bytes: w.stored + byte_size(out),
             mime: mime,
             origin: opts[:origin] || "elixir",
             created_at: opts[:created_at]
           }),
         :ok <- Warm.note(sha, mime, opts[:store] || EventStore) do
      {:ok, sha}
    else
      e ->
        abort_stream(w)
        e
    end
  end

  def abort_stream(w) do
    :file.close(w.fd)
    File.rm(w.tmp)
    :ok
  end

  def path(dir, <<a::binary-size(2), rest::binary>>), do: Path.join([dir, a, rest])

  @doc "The blobs directory of `store` (or `opts[:dir]`)."
  def blobs_dir(opts \\ []), do: dir(opts[:store] || EventStore, opts)

  @doc """
  A plain (decompressed) copy of the blob on disk, for `send_file` with Range requests:
  `{:ok, path, size}`. The copy lives in `<blobs_dir>/../blob_plain/` (a regenerable cache,
  pruned by `Polianka.Blobs.Gc`); it is written once by streaming the zstd file through a
  decompression context in chunks (never the whole blob in memory) to a temp file renamed into place.
  """
  def plain(sha, opts \\ []) do
    with {:ok, dir} <- blobs_dir(opts),
         src = path(dir, sha),
         true <- File.regular?(src) || {:error, :enoent} do
      dst = path(plain_dir(dir), sha)

      case File.stat(dst) do
        {:ok, %{size: n, type: :regular}} -> {:ok, dst, n}
        _ -> decompress_to(src, dst)
      end
    end
  end

  @doc false
  def plain_dir(blobs_dir), do: Path.join(Path.dirname(blobs_dir), "blob_plain")

  @chunk 1_048_576
  defp decompress_to(src, dst) do
    File.mkdir_p!(Path.dirname(dst))
    tmp = dst <> ".tmp#{System.unique_integer([:positive])}"
    {:ok, ctx} = :zstd.context(:decompress)

    try do
      File.open!(src, [:read, :binary, :raw], fn inp ->
        Raw.open_write!(:blob, tmp, fn out -> pump(inp, out, ctx) end)
      end)

      Raw.rename!(:blob, tmp, dst)
      {:ok, dst, File.stat!(dst).size}
    rescue
      e ->
        File.rm(tmp)
        {:error, e}
    after
      :zstd.close(ctx)
    end
  end

  defp pump(inp, out, ctx) do
    case :file.read(inp, @chunk) do
      :eof ->
        drain(out, ctx, :zstd.stream(ctx, <<>>))

      {:ok, data} ->
        drain(out, ctx, :zstd.stream(ctx, data))
        pump(inp, out, ctx)
    end
  end

  # `{:continue, rest, out}`: the output buffer filled before the input was consumed
  defp drain(out, ctx, {:continue, rest, o}),
    do:
      (
        :ok = :file.write(out, o)
        drain(out, ctx, :zstd.stream(ctx, rest))
      )

  defp drain(out, _ctx, {_, o}), do: :ok = :file.write(out, o)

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
