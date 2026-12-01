defmodule Polianka.Health.Sampler do
  @moduledoc """
  Overload signals (step 20). Every `:interval_ms` (default 5 s) reads `message_queue_len`, `memory` and
  `reductions` of each shared hot-path process and of the largest topic cells, publishes them as telemetry
  `[:polianka, :health, :sample]` and as the Health row `queues`. A queue that stays over `:queue_limit`
  (500) for `:window_ms` (30 s) raises a warning. Read-only, runs in its own process.
  """
  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    @enforce_keys [:opts]
    defstruct [:opts, over: %{}]
  end

  @key {__MODULE__, :rows}
  @shared [
    Polianka.EdgeLink.Client,
    Polianka.EdgeLink.Core,
    Polianka.EdgeLink.Local,
    Polianka.EventStore,
    Polianka.Edge.Runtime,
    Polianka.Roles
  ]
  @defaults [interval_ms: 5_000, queue_limit: 500, window_ms: 30_000, top_cells: 5, extra: []]

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Latest rows `[%{name, queue, memory, reductions, over_ms}]` (empty before the first sample)."
  def report, do: :persistent_term.get(@key, [])

  @doc "Warnings for rows whose queue stayed over the limit for the window."
  def warnings(rows \\ report(), window_ms \\ window()) do
    # the same `%{topic, warning}` shape as every other health source
    for %{over_ms: o} = r <- rows,
        o > 0 and o >= window_ms,
        do: %{topic: nil, warning: "#{r.name}: mailbox #{r.queue} for #{div(o, 1000)}s"}
  end

  # the configured window of the running sampler (30 s before the first tick)
  defp window, do: :persistent_term.get({__MODULE__, :window}, @defaults[:window_ms])

  @doc "Sample `targets` (`[{name, pid}]`); `over` maps name to the monotonic ms its queue first exceeded the limit."
  def sample(targets, over, now, limit) do
    rows =
      for {name, pid} <- targets,
          is_pid(pid),
          info = Process.info(pid, [:message_queue_len, :memory, :reductions]),
          info != nil do
        q = info[:message_queue_len]
        since = if q > limit, do: Map.get(over, name, now), else: nil

        %{
          name: inspect(name),
          key: name,
          queue: q,
          memory: info[:memory],
          reductions: info[:reductions],
          since: since,
          over_ms: if(since, do: now - since, else: 0)
        }
      end

    {rows, for(%{key: k, since: s} <- rows, s != nil, into: %{}, do: {k, s})}
  end

  @doc "Pids of the shared processes plus the `n` largest topic cells (by memory)."
  def targets(n, extra \\ []) do
    shared = for name <- @shared, pid = Process.whereis(name), do: {name, pid}
    shared ++ extra ++ largest_cells(n) ++ busiest(n)
  end

  # the direct event path (step 21): the busiest session mailboxes and topic writers
  defp busiest(n) do
    sessions =
      case Process.whereis(Polianka.Sessions) do
        nil -> []
        sup -> for {_, pid, _, _} <- DynamicSupervisor.which_children(sup), is_pid(pid), do: {{:session, pid}, pid}
      end

    writers =
      for [topic, pid] <- Registry.select(Polianka.Registry, [{{{:writer, :"$1"}, :"$2", :_}, [], [[:"$1", :"$2"]]}]),
          do: {{:writer, topic}, pid}

    (sessions ++ writers)
    |> Enum.map(fn {k, pid} -> {k, pid, Process.info(pid, :message_queue_len)} end)
    |> Enum.filter(fn {_, _, i} -> i != nil end)
    |> Enum.sort_by(fn {_, _, {_, q}} -> q end, :desc)
    |> Enum.take(n)
    |> Enum.map(fn {k, pid, _} -> {k, pid} end)
  end

  defp largest_cells(n) do
    case Process.whereis(Polianka.Topics) do
      nil ->
        []

      sup ->
        for {_, pid, _, _} <- DynamicSupervisor.which_children(sup), is_pid(pid), m = mem(pid) do
          {{:cell, pid}, pid, m}
        end
    end
    |> Enum.sort_by(&elem(&1, 2), :desc)
    |> Enum.take(n)
    |> Enum.map(fn {k, pid, _} -> {k, pid} end)
  end

  defp mem(pid) do
    kids =
      try do
        Supervisor.which_children(pid)
      catch
        :exit, _ -> []
      end

    for {_, p, _, _} <- kids,
        is_pid(p),
        i = Process.info(p, :memory),
        i != nil,
        reduce: 0,
        do: (acc -> acc + elem(i, 1))
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def init(opts) do
    o = Keyword.merge(@defaults, opts)
    send(self(), :tick)
    {:ok, %State{opts: o}}
  end

  @impl true
  def handle_info(:tick, %{opts: o} = st) do
    now = System.monotonic_time(:millisecond)
    {rows, over} = sample(targets(o[:top_cells], o[:extra]), st.over, now, o[:queue_limit])
    :persistent_term.put(@key, Enum.map(rows, &Map.drop(&1, [:key, :since])))
    :persistent_term.put({__MODULE__, :window}, o[:window_ms])

    for r <- rows do
      :telemetry.execute([:polianka, :health, :sample], Map.take(r, [:queue, :memory, :reductions]), %{name: r.name})
    end

    # which mailboxes were long, and when, in slow.log (stateless: no new process, hot-loads)
    Polianka.QueueSampler.sample()

    Process.send_after(self(), :tick, o[:interval_ms])
    {:noreply, %{st | over: over}}
  end

  def handle_info(_, st), do: {:noreply, st}
end
