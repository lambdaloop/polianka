defmodule Polianka.Core.CoreWatch do
  @moduledoc """
  Writes down why the edge core went down, and how long it was absent.

  The edge core (`Polianka.EdgeLink.Core`) is a supervised child, so its supervisor restarts it. This process only
  watches: it monitors the core (named by the required `:core` option, passed in by the supervisor) and keeps the
  core's mailbox length from its last sample. On the core's `:DOWN` it writes one `edge_core_exit` note with the exit
  reason and that length; once the supervisor brings the core back it writes `edge_core_back` with the gap. The notes
  go to the slow log (`Polianka.SlowLog`), so the next absence has its reason on disk.
  """
  use GenServer
  require Logger

  alias Polianka.SlowLog

  @sample_ms 1_000
  @reattach_ms 20

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    st = %{
      core: Keyword.fetch!(opts, :core),
      note: Keyword.get(opts, :note, &SlowLog.note/3),
      sample_ms: Keyword.get(opts, :sample_ms, @sample_ms),
      ref: nil,
      pid: nil,
      mailbox: -1,
      down_at: nil,
      restarts: 0
    }

    send(self(), :attach)
    Process.send_after(self(), :sample, st.sample_ms)
    {:ok, st}
  end

  @impl true
  def handle_info(:attach, st) do
    case Process.whereis(st.core) do
      nil ->
        Process.send_after(self(), :attach, @reattach_ms)
        {:noreply, st}

      pid ->
        ref = Process.monitor(pid)
        st = %{st | ref: ref, pid: pid} |> sample()
        {:noreply, if(st.down_at, do: back(st), else: st)}
    end
  end

  def handle_info(:sample, st) do
    Process.send_after(self(), :sample, st.sample_ms)
    {:noreply, sample(st)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{ref: ref} = st) do
    st = %{st | ref: nil, pid: nil, down_at: System.monotonic_time(:millisecond), restarts: st.restarts + 1}
    Logger.warning("edge core #{inspect(st.core)} exited (#{format(reason)}); waiting for its supervisor")

    st.note.(:edge_core_exit, 0, %{
      "reason" => format(reason),
      "mailbox_last" => st.mailbox,
      "restarts" => st.restarts
    })

    send(self(), :attach)
    {:noreply, st}
  end

  def handle_info(_msg, st), do: {:noreply, st}

  defp sample(%{pid: nil} = st), do: st

  defp sample(%{pid: pid} = st) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} -> %{st | mailbox: n}
      _ -> st
    end
  end

  defp back(st) do
    gap_ms = System.monotonic_time(:millisecond) - st.down_at
    st.note.(:edge_core_back, gap_ms, %{"restarts" => st.restarts, "pid" => inspect(st.pid)})
    %{st | down_at: nil}
  end

  defp format(reason), do: reason |> inspect(limit: 20, printable_limit: 300) |> String.slice(0, 500)
end
