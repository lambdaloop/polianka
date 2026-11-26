defmodule Polianka.Edge.Runtime.JobsFeed do
  @moduledoc """
  One per live jcode session: owns that node's `Polianka.Jobs` tracker and forwards the
  session's `background_progress` fanout events into it. Rows go out through
  `HostDeps.emit/4` (the owning runtime's publish). Registered as `{:jobs_feed, sid}`.
  """
  use GenServer, restart: :transient
  alias Polianka.Edge.Runtime.HostDeps

  @vsn 2

  defmodule State do
    @moduledoc false
    @enforce_keys [:sid, :jobs]
    defstruct [:sid, :jobs, vsn: 2]
  end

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
        Keyword.merge(
          [
            node: sid,
            emit: &HostDeps.emit/4,
            on_rows: {__MODULE__, :work_update, [o[:runtime] || Polianka.Edge.Runtime, sid]}
          ],
          Keyword.take(o, [:jcode_home, :tmpdir, :resync_ms, :tail_ms, :env]) ++ resolve_opt(o, m, sid)
        )
      )

    {:ok, %State{sid: sid, jobs: jobs}}
  end

  @impl true
  def handle_info({:session_event, _id, %{"ev" => "background_progress"} = ev}, st) do
    Polianka.Jobs.progress(st.jobs, Map.delete(ev, "ev"))
    {:noreply, st}
  end

  def handle_info({:session_event, _id, %{"ev" => ev}}, st) when ev in ["exit", "closed"], do: {:stop, :normal, st}
  def handle_info(_, st), do: {:noreply, st}

  # a session's jcode home, private /tmp and jcode session id come from its Session.Server (they
  # change when the daemon is relaunched), so the tracker resolves them at every resync
  defp resolve_opt(o, m, sid) do
    if o[:jcode_home] || is_nil(m), do: [], else: [resolve: {__MODULE__, :paths, [m, sid]}]
  end

  @doc false
  def paths(m, sid) do
    info =
      try do
        m.info(sid)
      catch
        :exit, _ -> nil
      end

    case info do
      %{} = i ->
        home = i[:home] || i["home"]
        run = i[:run] || i["run"]
        tmp = Polianka.Broker.Glue.private_tmp(sid, fn _ -> i end) || (run && Path.join(run, "tmp"))

        %{
          home: home,
          tmp: tmp,
          jsid: i[:jsid] || i["jsid"],
          env: if(home, do: %{"JCODE_STATE_DIR" => Path.join(home, "state")}, else: nil)
        }

      _ ->
        nil
    end
  end

  @doc "C39: running agent / job names of the host rows, sent to the runtime as the session's work snapshot."
  def work_update(runtime, sid, rows) do
    names = fn k ->
      for(r <- rows, r["kind"] == k, r["status"] == "running", r["deleted"] != true, do: to_string(r["name"]))
      |> Enum.take(12)
    end

    Polianka.Edge.Runtime.work(runtime, sid, %{"agents" => names.("agent"), "jobs" => names.("task")})
  end

  @impl true
  def handle_call(:rows, _f, st), do: {:reply, Polianka.Jobs.rows(st.jobs), st}
  def handle_call({:pull, id, opts}, _f, st), do: {:reply, Polianka.Jobs.pull(st.jobs, id, opts), st}

  @doc "R49: `subagent_pull` against session `sid`'s tracker (`{:error, :no_tracker}` when none runs)."
  def pull(sid, id, opts) do
    case whereis(sid) do
      nil -> {:error, :no_tracker}
      pid -> GenServer.call(pid, {:pull, id, opts}, 10_000)
    end
  catch
    :exit, _ -> {:error, :no_tracker}
  end

  @impl true
  def code_change(_old, %State{} = st, _extra), do: {:ok, %{st | vsn: @vsn}}
  def code_change(_old, %{} = st, _extra), do: {:ok, struct(State, Map.put(st, :vsn, @vsn))}
end
