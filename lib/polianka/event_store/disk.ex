defmodule Polianka.EventStore.Disk do
  @moduledoc """
  Free-space check (§6.3): `df -Pk <dir>` under MuonTrap with a 10 s timeout, run in a
  task so an NFS hang never blocks the writer. <5 % free: warn + banner; <1 %:
  `Polianka.EventStore.spawns_allowed?/1` turns false. Events keep flowing either way.
  """
  require Logger
  alias Polianka.EventStore

  @doc false
  def start(st, from) do
    dir = st.dir
    df = st.df

    case st.disk_task do
      nil ->
        task = Task.async(fn -> df.(dir) end)
        %{st | disk_task: Map.put(task, :waiters, List.wrap(from))}

      t ->
        %{st | disk_task: %{t | waiters: List.wrap(from) ++ t.waiters}}
    end
  end

  @doc false
  def done(st, res) do
    waiters = st.disk_task.waiters
    st = %{st | disk_task: nil}

    st =
      case res do
        {:ok, pct} ->
          level = level(pct)
          if level != st.disk, do: Logger.warning("event store disk: #{level}, #{pct}% free in #{st.dir}")
          EventStore.put_term(st, :disk, level)
          if st.mode != :full, do: EventStore.put_term(st, :banner, EventStore.disk_banner(level, pct))
          %{st | disk: level, free_pct: pct}

        other ->
          Logger.warning("event store disk check failed: #{inspect(other)}")
          st
      end

    Enum.each(waiters, &GenServer.reply(&1, {st.disk, st.free_pct}))
    st
  end

  def level(pct) when pct < 1.0, do: :low
  def level(pct) when pct < 5.0, do: :warn
  def level(_), do: :ok

  @doc "Percent of the filesystem's space available to us, rounded to 0.1."
  def free_pct(dir) do
    case MuonTrap.cmd("df", ["-Pk", dir], timeout: 10_000, stderr_to_stdout: true) do
      {out, 0} ->
        [_hdr, line | _] = String.split(out, "\n", trim: true)
        [_fs, size, _used, avail | _] = String.split(line)
        {size, avail} = {String.to_integer(size), String.to_integer(avail)}
        {:ok, Float.round(avail * 100 / max(size, 1), 1)}

      {out, status} ->
        {:error, {status, out}}
    end
  end
end
