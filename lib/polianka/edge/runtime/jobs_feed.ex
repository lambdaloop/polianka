defmodule Polianka.Edge.Runtime.JobsFeed do
  @moduledoc """
  One per live jcode session: owns that node's `Polianka.Jobs` tracker and forwards the
  session's `background_progress` fanout events into it. Rows go out through
  `HostDeps.emit/4` (the owning runtime's publish). Registered as `{:jobs_feed, sid}`.
  """
  use GenServer, restart: :transient
  alias Polianka.Edge.Runtime.HostDeps

  def start_link(o), do: GenServer.start_link(__MODULE__, o, name: name(o[:sid]))
  def name(sid), do: {:via, Registry, {Polianka.Registry, {:jobs_feed, sid}}}

  def whereis(sid) do
    case Registry.lookup(Polianka.Registry, {:jobs_feed, sid}) do
      [{pid, _}] -> pid
      _ -> nil
    end
  end

  @impl true
  def init(o) do
    sid = Keyword.fetch!(o, :sid)
    m = o[:session]

    if m && function_exported?(m, :subscribe, 1) do
      try do
        m.subscribe(sid)
      catch
        :exit, _ -> :ok
      end
    end

    {:ok, jobs} =
      Polianka.Jobs.start_link(
        Keyword.merge([node: sid, emit: &HostDeps.emit/4], Keyword.take(o, [:jcode_home, :tmpdir, :resync_ms, :tail_ms, :env]))
      )

    {:ok, %{sid: sid, jobs: jobs}}
  end

  @impl true
  def handle_info({:session_event, _id, %{"ev" => "background_progress"} = ev}, st) do
    Polianka.Jobs.progress(st.jobs, Map.delete(ev, "ev"))
    {:noreply, st}
  end

  def handle_info({:session_event, _id, %{"ev" => ev}}, st) when ev in ["exit", "closed"], do: {:stop, :normal, st}
  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def handle_call(:rows, _f, st), do: {:reply, Polianka.Jobs.rows(st.jobs), st}
end
