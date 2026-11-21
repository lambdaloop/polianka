defmodule Polianka.EventStore.Fsync do
  @moduledoc """
  Durable file writes for segments, backups and blobs: write a temp file, `fsync` it,
  rename it into place, then `fsync` the directory so the rename itself survives a
  crash or power loss.

  OTP cannot open a directory (`:file.open/2` returns `:eisdir`), so the directory
  sync runs GNU coreutils `sync <dir>` (which opens the path read-only and calls
  fsync). It costs one short subprocess per call; blob imports batch it per directory.
  """

  @doc "Write `data` to `path` atomically and durably. `verify` (optional) checks the synced temp file before the rename."
  def write_atomic(path, data, verify \\ nil) do
    dir = Path.dirname(path)
    tmp = path <> ".tmp#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(dir),
         :ok <- write_sync(tmp, data),
         :ok <- run_verify(verify, tmp),
         :ok <- File.rename(tmp, path),
         :ok <- sync_dir(dir) do
      :ok
    else
      e ->
        File.rm(tmp)
        e
    end
  end

  defp run_verify(nil, _), do: :ok
  defp run_verify(f, tmp), do: f.(tmp)

  @doc "Write and fsync one file (no rename)."
  def write_sync(path, data) do
    with {:ok, fd} <- :file.open(path, [:write, :raw, :binary]) do
      try do
        with :ok <- :file.write(fd, data), do: :file.sync(fd)
      after
        :file.close(fd)
      end
    end
  end

  @doc "fsync a file that is already written (e.g. a detached SQLite backup)."
  def sync_file(path) do
    with {:ok, fd} <- :file.open(path, [:read, :append, :raw, :binary]) do
      try do
        :file.sync(fd)
      after
        :file.close(fd)
      end
    end
  end

  @doc "fsync a directory entry list."
  def sync_dir(dir), do: sync_dirs([dir])

  @doc "fsync several directories with one `sync` process."
  def sync_dirs([]), do: :ok

  def sync_dirs(dirs) do
    case System.cmd("sync", dirs, stderr_to_stdout: true) do
      {_, 0} -> :ok
      {out, st} -> {:error, {:sync_dir, dirs, st, String.trim(out)}}
    end
  rescue
    e -> {:error, {:sync_dir, dirs, Exception.message(e)}}
  end
end
