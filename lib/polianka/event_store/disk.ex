defmodule Polianka.EventStore.Disk do
  @moduledoc """
  Free-space check (§6.3): `df -Pk <dir>` under MuonTrap with a 10 s timeout, run in a
  task so an NFS hang never blocks the writer. Thresholds are absolute bytes, so a
  huge share with a small free percentage is fine (200 TB at 4.3 % free = 8.6 TB):

    * `:low`  - available < max(2 % of size, 20 GB): banner, and
      `Polianka.EventStore.spawns_allowed?/1` turns false; segments and backups pause
    * `:warn` - available < 100 GB: banner
    * `:ok`   - otherwise

  Events keep flowing either way. The `df` option (a fun `dir -> {:ok, %{size:, avail:}}`
  in bytes) replaces the real check in tests.
  """
  require Logger
  alias Polianka.EventStore

  @doc false
  def start(st, from) do
    dir = st.dir
    df = st.disk.df

    case st.disk.task do
      nil ->
        task = Task.async(fn -> safe_df(df, dir, 2) end)
        put_in(st.disk.task, Map.put(task, :waiters, List.wrap(from)))

      t ->
        put_in(st.disk.task, %{t | waiters: List.wrap(from) ++ t.waiters})
    end
  end

  # MuonTrap's port is linked to the caller, and now and then (first check of a fresh node, under the unit) the
  # caller dies from a stray :epipe exit signal that try/catch cannot see while df itself works. The call runs in
  # a monitored child, so only the child dies, and the check is tried once more.
  @doc false
  def safe_df(df, dir, tries) do
    res = isolated(fn -> df.(dir) end)

    case res do
      {:ok, _} ->
        res

      _ when tries > 1 ->
        Process.sleep(500)
        safe_df(df, dir, tries - 1)

      _ ->
        res
    end
  end

  defp isolated(fun) do
    {pid, ref} =
      spawn_monitor(fn ->
        exit({:df_result, try_call(fun)})
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {:df_result, r}} -> r
      {:DOWN, ^ref, :process, ^pid, why} -> {:error, why}
    after
      30_000 ->
        Process.exit(pid, :kill)
        {:error, :timeout}
    end
  end

  defp try_call(fun) do
    fun.()
  catch
    kind, why -> {:error, {kind, why}}
  end

  @doc false
  def done(st, res) do
    waiters = st.disk.task.waiters
    st = put_in(st.disk.task, nil)

    st =
      case res do
        {:ok, %{size: _, avail: _} = info} ->
          info = Map.put(info, :pct, pct(info))
          level = level(info)

          if level != st.disk.mode,
            do: Logger.warning("event store disk: #{level}, #{gb(info.avail)} GB (#{info.pct}%) free in #{st.dir}")

          EventStore.put_term(st, :disk, level)
          if st.mode != :full, do: EventStore.put_term(st, :banner, EventStore.disk_banner(level, info))
          %{st | disk: %{st.disk | mode: level, free_pct: info}}

        other ->
          Logger.warning("event store disk check failed: #{inspect(other)}")
          st
      end

    Enum.each(waiters, &GenServer.reply(&1, {st.disk.mode, st.disk.free_pct}))
    st
  end

  @gb 1_000_000_000
  @low_bytes 20 * @gb
  @low_frac 0.02
  @warn_bytes 100 * @gb

  @doc "`:low | :warn | :ok` for `%{size:, avail:}` in bytes (see the moduledoc)."
  def level(%{size: size, avail: avail}) do
    cond do
      avail < max(size * @low_frac, @low_bytes) -> :low
      avail < @warn_bytes -> :warn
      true -> :ok
    end
  end

  def pct(%{size: size, avail: avail}), do: Float.round(avail * 100 / max(size, 1), 1)
  def gb(bytes), do: Float.round(bytes / @gb, 1)

  @doc "`{:ok, %{size:, avail:}}` in bytes for the filesystem holding `dir`."
  def free(dir, primary \\ &muontrap_df/1) do
    case safe_primary(primary, dir) do
      {:ok, _} = ok -> ok
      # Under the systemd unit the first check after boot has failed with :epipe from
      # the muontrap port; coreutils `timeout` gives the same bound without it.
      _ -> plain_df(dir)
    end
  end

  defp safe_primary(f, dir) do
    f.(dir)
  catch
    kind, why -> {:error, {kind, why}}
  end

  @doc false
  def muontrap_df(dir) do
    case MuonTrap.cmd("df", ["-Pk", dir], timeout: 10_000, stderr_to_stdout: true) do
      {out, 0} -> parse_df(out)
      {out, status} -> {:error, {status, out}}
    end
  catch
    kind, why -> {:error, {kind, why}}
  end

  defp plain_df(dir) do
    case System.cmd("timeout", ["-s", "KILL", "10", "df", "-Pk", dir], stderr_to_stdout: true) do
      {out, 0} -> parse_df(out)
      {out, status} -> {:error, {status, out}}
    end
  catch
    kind, why -> {:error, {kind, why}}
  end

  @doc "Parse POSIX `df -Pk` output (1024-byte blocks) into bytes."
  def parse_df(out) do
    with [_hdr, line | _] <- String.split(out, "\n", trim: true),
         [_fs, size, _used, avail | _] <- String.split(line),
         {size, ""} <- Integer.parse(size),
         {avail, ""} <- Integer.parse(avail) do
      {:ok, %{size: size * 1024, avail: avail * 1024}}
    else
      _ -> {:error, {:bad_df, out}}
    end
  end
end
