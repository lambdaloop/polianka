defmodule Polianka.TopicLink.Transcribe do
  @moduledoc """
  Hub-side transcript of node-owned topics. A topic node writes its sessions' `transcript_entry` entities into its
  own `topic.db`; the link replicates events only. Before the migration the hub's `Topic.Writer` projected them
  (`EdgeLink.Native.project`), so the hub's session pages (`/s/<sid>`, search) read them. This process does the
  transcript step of that projection for events the replica applied (`Native.put_transcript/5`), one batch
  after the other, so a session's entries keep their order. Protocol events are not made here: the node appends
  them as events and they replicate.

  Casts only: the link hub never waits for it. It is started on first use under `Polianka.Core.Supervisor`
  (so a hot load needs no restart). `backfill/3` re-projects what is already in the hub's copy (idempotent:
  entry ids derive from event ids).
  """
  use GenServer
  require Logger

  alias Polianka.EdgeLink.Native
  alias Polianka.EventStore

  @page 500

  def start_link(_ \\ []), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil), do: {:ok, nil}

  @doc "Project the transcript of `events` (already stored in `store`) of `topic`. Best effort, async."
  def cast(store, topic, events) do
    case ensure() do
      {:ok, pid} -> GenServer.cast(pid, {:project, store, topic, events})
      {:error, :no_core} -> :ok
      {:error, e} -> Logger.error("transcribe for #{topic} not running: #{inspect(e)}")
    end

    :ok
  end

  @doc "Re-project the hub's copy of `topic` from `from_seq` on. Returns the count of events read."
  def backfill(store \\ EventStore, topic, from_seq) do
    pages(store, topic, from_seq - 1, 0)
  end

  defp pages(store, topic, after_seq, n) do
    case EventStore.read(store, topic, after_seq, @page) do
      {:ok, []} ->
        n

      {:ok, evs} ->
        {:ok, pid} = ensure()
        :ok = GenServer.call(pid, {:project, store, topic, evs}, 60_000)
        pages(store, topic, List.last(evs)["seq"], n + length(evs))

      e ->
        raise "backfill read of #{topic} failed: #{inspect(e)}"
    end
  end

  defp ensure do
    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) -> {:ok, pid}
      # no core supervisor: a bare test or a topic node, where the replica does not run
      nil -> if Process.whereis(Polianka.Core.Supervisor), do: start_child(), else: {:error, :no_core}
    end
  end

  defp start_child do
    case Supervisor.start_child(Polianka.Core.Supervisor, __MODULE__) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, :already_present} -> restart_child()
      {:error, _} = e -> e
    end
  catch
    :exit, e -> {:error, e}
  end

  defp restart_child do
    case Supervisor.restart_child(Polianka.Core.Supervisor, __MODULE__) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, _} = e -> e
    end
  end

  @impl true
  def handle_cast({:project, store, topic, evs}, st) do
    project(store, topic, evs)
    {:noreply, st}
  end

  @impl true
  def handle_call({:project, store, topic, evs}, _from, st) do
    project(store, topic, evs)
    {:reply, :ok, st}
  end

  # the transcript step of `Native.project/4` per session; a failed session does not stop the others
  defp project(store, topic, evs) do
    for {sid, list} <- Enum.group_by(evs, &(is_map(&1["payload"]) && &1["payload"]["sid"])),
        is_binary(sid),
        do: put(store, topic, sid, list)

    :ok
  end

  defp put(store, topic, sid, list) do
    Native.put_transcript(EventStore, store, topic, sid, list)
  rescue
    e -> Logger.error("transcript of #{sid} in #{topic} failed: " <> Exception.format(:error, e, __STACKTRACE__))
  catch
    :exit, e -> Logger.error("transcript of #{sid} in #{topic} failed: #{inspect(e)}")
  end
end
