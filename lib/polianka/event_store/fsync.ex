defmodule Polianka.EventStore.Fsync do
  @moduledoc """
  Durable file writes for segments, backups and blobs: write a temp file, `fsync` it,
  rename it into place, then `fsync` the directory so the rename itself survives a
  crash or power loss.

  The directory sync opens the directory with `:file.open(dir, [:read, :raw, :directory])`
  (OTP 26+) and calls `:file.sync/1`: a plain fsync, no subprocess (the old `sync <dir>`
  OS process cost ~9 ms per call on a local disk and showed up on every session state write).
  Setting `:fsync_sync_bin` (tests, or an OTP without the `:directory` mode) runs that
  executable under MuonTrap instead.
  """
  require Logger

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

  # A hung NFS server must not pin the caller forever (audit R2): `sync` runs under MuonTrap with a
  # timeout (the process is killed on timeout or when the caller dies) and a failure is logged.
  def sync_dirs(dirs) do
    ms = Application.get_env(:polianka, :fsync_dir_ms, 20_000)

    r =
      case Application.get_env(:polianka, :fsync_sync_bin) do
        nil -> native_sync(dirs, ms)
        exe -> cmd_sync(exe, dirs, ms)
      end

    with {:error, e} <- r do
      Logger.error("fsync: directory sync failed: #{inspect(e, limit: 10)}")
      :telemetry.execute([:polianka, :fsync, :dir_failed], %{count: 1}, %{dirs: dirs, error: e})
    end

    r
  end

  defp cmd_sync(exe, dirs, ms) do
    case MuonTrap.cmd(exe, dirs, stderr_to_stdout: true, timeout: ms) do
      {_, 0} -> :ok
      {_, :timeout} -> {:error, {:sync_dir, dirs, :timeout}}
      {out, st} -> {:error, {:sync_dir, dirs, st, String.trim(out)}}
    end
  rescue
    e -> {:error, {:sync_dir, dirs, Exception.message(e)}}
  end

  # one short-lived task per call so a hung NFS server cannot pin the caller (audit R2): on timeout the
  # caller gets {:error, ...} and the task is dropped (a blocked fsync ends when the server answers)
  defp native_sync(dirs, ms) do
    task = Task.async(fn -> Enum.find_value(dirs, :ok, &sync_one/1) end)

    case Task.yield(task, ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, :ok} -> :ok
      {:ok, {:error, e}} -> {:error, {:sync_dir, dirs, e}}
      {:exit, why} -> {:error, {:sync_dir, dirs, {:exit, why}}}
      nil -> {:error, {:sync_dir, dirs, :timeout}}
    end
  end

  defp sync_one(dir) do
    case :file.open(String.to_charlist(dir), [:read, :raw, :directory]) do
      {:ok, fd} ->
        try do
          case :file.sync(fd) do
            :ok -> nil
            {:error, e} -> {:error, e}
          end
        after
          :file.close(fd)
        end

      {:error, e} ->
        {:error, e}
    end
  end
end
