defmodule Polianka.Keeper do
  @moduledoc """
  Runs an optional service (a child spec) and restarts it with backoff, forever, without
  ever crashing itself. Use it for services whose crash loop must not escalate to the parent
  supervisor and take unrelated children down (§3.2: the Local listener for pi adapters must
  not take Sessions with it). Backoff doubles from `:base_ms` (default 500) up to `:max_ms`
  (default 30 s) and resets after the child stayed up for `:stable_ms` (default 60 s).
  """
  use GenServer
  require Logger

  @vsn 1

  @enforce_keys [:spec]
  defstruct [:spec, :pid, :mref, :started_at, base: 500, max: 30_000, stable: 60_000, fails: 0]

  @type t :: %__MODULE__{
          spec: term(),
          pid: pid() | nil,
          mref: reference() | nil,
          started_at: integer() | nil,
          base: pos_integer(),
          max: pos_integer(),
          stable: pos_integer(),
          fails: non_neg_integer()
        }

  def child_spec({spec, opts}) do
    spec = Supervisor.child_spec(spec, [])
    %{id: {__MODULE__, spec.id}, start: {__MODULE__, :start_link, [{spec, opts}]}, shutdown: 15_000}
  end

  def child_spec(spec), do: child_spec({spec, []})

  def start_link({spec, opts}), do: GenServer.start_link(__MODULE__, {spec, opts})

  @doc "pid of the kept child, or nil while it is down"
  def child(keeper), do: GenServer.call(keeper, :child, 5_000)

  @impl true
  def init({spec, opts}) do
    Process.flag(:trap_exit, true)

    st = %__MODULE__{
      spec: spec,
      base: Keyword.get(opts, :base_ms, 500),
      max: Keyword.get(opts, :max_ms, 30_000),
      stable: Keyword.get(opts, :stable_ms, 60_000)
    }

    {:ok, st, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, st), do: {:noreply, start(st)}

  @impl true
  def handle_call(:child, _from, st), do: {:reply, st.pid, st}

  @impl true
  def handle_info(:start, st), do: {:noreply, start(st)}

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{mref: ref} = st), do: {:noreply, down(st, reason)}

  # the child is linked through its start_link; its exit arrives here too (trap_exit)
  def handle_info({:EXIT, pid, reason}, %{pid: pid} = st) do
    if st.mref, do: Process.demonitor(st.mref, [:flush])
    {:noreply, down(st, reason)}
  end

  def handle_info({:EXIT, _pid, _reason}, st), do: {:noreply, st}
  def handle_info(_msg, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, %{pid: pid}) when is_pid(pid) do
    Process.unlink(pid)
    ref = Process.monitor(pid)
    Process.exit(pid, :shutdown)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      10_000 -> Process.exit(pid, :kill)
    end
  end

  def terminate(_reason, _st), do: :ok

  @impl true
  # rebuild the struct so fields added since the old code get their defaults
  def code_change(_old, st, _extra) when is_map(st), do: {:ok, struct(__MODULE__, Map.drop(st, [:__struct__]))}

  defp start(st) do
    {m, f, a} = st.spec.start

    result =
      try do
        apply(m, f, a)
      catch
        kind, why -> {:error, {kind, why}}
      end

    case result do
      {:ok, pid} when is_pid(pid) ->
        %{st | pid: pid, mref: Process.monitor(pid), started_at: now()}

      {:ok, pid, _info} when is_pid(pid) ->
        %{st | pid: pid, mref: Process.monitor(pid), started_at: now()}

      other ->
        retry(st, {:start_failed, other})
    end
  end

  defp down(st, reason) do
    fails = if st.started_at && now() - st.started_at >= st.stable, do: 0, else: st.fails
    retry(%{st | pid: nil, mref: nil, started_at: nil, fails: fails}, reason)
  end

  defp retry(st, reason) do
    delay = min(st.base * Integer.pow(2, min(st.fails, 20)), st.max)
    Logger.warning("keeper: #{inspect(st.spec.id)} down (#{inspect(reason, limit: 20)}), restart in #{delay} ms")
    Process.send_after(self(), :start, delay)
    %{st | fails: st.fails + 1}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
