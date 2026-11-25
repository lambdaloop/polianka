defmodule Polianka.Edge.Runtime.Mirror do
  @moduledoc """
  ETS mirror of session rows and in-flight counters that fast-lane callers read
  """
  import Polianka.Edge.Runtime.Util

  # one table per runtime process, named after its pid, so a caller holding either the pid or the registered name
  # finds it
  @doc false
  # credo:disable-for-next-line
  def mirror_table(pid) when is_pid(pid), do: :"edge mirror #{inspect(pid)}"

  @doc false
  def mirror_for(server) when is_pid(server), do: mirror_table(server)
  def mirror_for(server) when is_atom(server) and not is_nil(server) do
    case Process.whereis(server) do
      pid when is_pid(pid) -> mirror_table(pid)
      _ -> nil
    end
  end
  def mirror_for(_server), do: nil

  @doc false
  def mget(tab, key) do
    case :ets.lookup(tab, key) do
      [{_, v}] -> v
      [] -> nil
    end
  end

  @doc false
  def mput(tab, key, v), do: :ets.insert(tab, {key, v})

  @doc false
  def mirror_all(st) do
    Enum.each(st.sessions, fn {sid, s} -> mput(st.mirror, {:row, sid}, s) end)
    mirror_base(st)
  end

  # opts, runtimes and autonomy: what a fast-lane caller needs besides the session row
  @doc false
  def mirror_base(st) do
    mput(st.mirror, :base, %{o: st.o, autonomy: st.autonomy})
    st
  end

  # Commands queued in this process's mailbox per session (:any for commands without one). A message takes the
  # fast lane only when nothing is queued for its session, so sends to one session keep their order.
  @doc false
  def inflight(nil, _cmd, _dir), do: :ok
  def inflight(tab, cmd, dir) when is_map(cmd) do
    key = {:inflight, sid(cmd) || :any}
    try do
      if dir == :inc,
        do: :ets.update_counter(tab, key, {2, 1}, {key, 0}),
        else: :ets.update_counter(tab, key, {2, -1, 0, 0}, {key, 0})
    rescue
      ArgumentError -> :ok
    end
    :ok
  end
  def inflight(_tab, _cmd, _dir), do: :ok

  @doc false
  def inflight_count(tab, sid), do: mget(tab, {:inflight, sid}) || 0
end
