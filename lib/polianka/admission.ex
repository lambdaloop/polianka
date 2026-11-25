defmodule Polianka.Admission do
  @moduledoc """
  Counting semaphore with a bounded FIFO wait queue and per-key failure cooldown, used to
  admit `/ws/ext` hello replays (`PoliankaWeb.ExtSocket`): at most `max` (default 2) run at
  once, up to `queue` (default 32) wait (each at most `wait_ms`), the rest are refused at
  once with a jittered retry hint so reconnecting roots spread out instead of stampeding
  the single store writer.

  A key whose run failed with a store timeout (`cooldown/2`) is refused until a jittered,
  doubling backoff of 5-30 s has passed, so a flapping root cannot re-trigger the replay
  faster than that.

      Polianka.Admission.run("t_x", fn -> work() end)
      #=> {:ok, result} | {:error, :busy, retry_ms} | {:error, :cooldown, retry_ms}

  Holders and waiters are monitored: a crashed holder frees its slot. The server starts
  lazily (unlinked, named) on first use if no supervisor started it.
  """
  use GenServer

  @max 2
  @queue 32
  @wait_ms 20_000
  @cool_min 5_000
  @cool_max 30_000

  @opts_schema [
    name: [type: :any, doc: "registered name"],
    max: [type: :pos_integer, default: @max, doc: "concurrent slots"],
    queue: [type: :non_neg_integer, default: @queue, doc: "waiting-queue length"],
    wait_ms: [type: :non_neg_integer, default: @wait_ms, doc: "longest wait for a slot"],
    cool_min: [type: :non_neg_integer, default: @cool_min, doc: "shortest failure backoff"],
    cool_max: [type: :non_neg_integer, default: @cool_max, doc: "longest failure backoff"]
  ]

  @doc false
  def opts_schema, do: @opts_schema

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Run `fun` holding a slot of `server` for `key`."
  def run(key, fun, opts \\ []) do
    server = ensure(Keyword.get(opts, :server, __MODULE__))

    case GenServer.call(server, {:acquire, key}, :infinity) do
      :ok ->
        try do
          {:ok, fun.()}
        after
          GenServer.cast(server, {:release, self()})
        end

      {:error, _, _} = e ->
        e
    end
  end

  @doc "Record a store-timeout failure for `key`: refuse it for a jittered 5-30 s backoff."
  def cooldown(key, opts \\ []), do: GenServer.call(ensure(Keyword.get(opts, :server, __MODULE__)), {:cooldown, key}, 5_000)

  @doc "Forget `key`'s failures (after a successful run)."
  def clear(key, opts \\ []), do: GenServer.cast(ensure(Keyword.get(opts, :server, __MODULE__)), {:clear, key})

  @doc "%{running: n, waiting: n, max: n}"
  def stats(server \\ __MODULE__), do: GenServer.call(ensure(server), :stats, 5_000)

  defp ensure(server) when is_pid(server), do: server

  defp ensure(name) do
    case Process.whereis(name) do
      nil ->
        case GenServer.start(__MODULE__, [], name: name) do
          {:ok, pid} -> pid
          {:error, {:already_started, pid}} -> pid
        end

      pid ->
        pid
    end
  end

  # ---------------------------------------------------------------- server

  @impl true
  def init(opts) do
    opts = Polianka.Opts.validate!(opts, @opts_schema)

    {:ok,
     %{
       max: Keyword.get(opts, :max, @max),
       qmax: Keyword.get(opts, :queue, @queue),
       wait_ms: Keyword.get(opts, :wait_ms, @wait_ms),
       cool_min: Keyword.get(opts, :cool_min, @cool_min),
       cool_max: Keyword.get(opts, :cool_max, @cool_max),
       # holder pid => monitor ref
       running: %{},
       # queue of {from, mref, timer}
       waiting: :queue.new(),
       # key => {not_before_ms, failures}
       cool: %{}
     }}
  end

  @impl true
  def handle_call({:acquire, key}, {pid, _} = from, st) do
    now = System.monotonic_time(:millisecond)

    case Map.get(st.cool, key) do
      {nb, _} when nb > now ->
        {:reply, {:error, :cooldown, nb - now}, st}

      _ ->
        cond do
          map_size(st.running) < st.max ->
            {:reply, :ok, grant(st, pid)}

          :queue.len(st.waiting) < st.qmax ->
            mref = Process.monitor(pid)
            timer = Process.send_after(self(), {:wait_timeout, mref}, st.wait_ms)
            {:noreply, %{st | waiting: :queue.in({from, mref, timer}, st.waiting)}}

          true ->
            {:reply, {:error, :busy, jitter(1_000, 5_000)}, st}
        end
    end
  end

  def handle_call({:cooldown, key}, _from, st) do
    n = case Map.get(st.cool, key) do
      {_, n} -> n + 1
      nil -> 1
    end

    base = min(st.cool_min * Integer.pow(2, n - 1), st.cool_max)
    ms = max(st.cool_min, jitter(div(base, 2), base)) |> min(st.cool_max)
    {:reply, ms, %{st | cool: Map.put(st.cool, key, {System.monotonic_time(:millisecond) + ms, n})}}
  end

  def handle_call(:stats, _from, st),
    do: {:reply, %{running: map_size(st.running), waiting: :queue.len(st.waiting), max: st.max}, st}

  @impl true
  def handle_cast({:release, pid}, st), do: {:noreply, release(st, pid)}
  def handle_cast({:clear, key}, st), do: {:noreply, %{st | cool: Map.delete(st.cool, key)}}

  @impl true
  def handle_info({:DOWN, mref, :process, pid, _}, st) do
    if Map.get(st.running, pid) == mref,
      do: {:noreply, release(st, pid)},
      else: {:noreply, %{st | waiting: drop(st.waiting, mref)}}
  end

  def handle_info({:wait_timeout, mref}, st) do
    case Enum.find(:queue.to_list(st.waiting), fn {_, m, _} -> m == mref end) do
      {from, _, _} ->
        Process.demonitor(mref, [:flush])
        GenServer.reply(from, {:error, :busy, jitter(1_000, 5_000)})
        {:noreply, %{st | waiting: drop(st.waiting, mref)}}

      nil ->
        {:noreply, st}
    end
  end

  def handle_info(_, st), do: {:noreply, st}

  defp grant(st, pid), do: %{st | running: Map.put(st.running, pid, Process.monitor(pid))}

  defp release(st, pid) do
    case Map.pop(st.running, pid) do
      {nil, _} ->
        st

      {mref, running} ->
        Process.demonitor(mref, [:flush])
        next(%{st | running: running})
    end
  end

  # hand the freed slot to the oldest live waiter
  defp next(st) do
    case :queue.out(st.waiting) do
      {{:value, {{pid, _} = from, mref, timer}}, q} ->
        Process.cancel_timer(timer)
        Process.demonitor(mref, [:flush])

        if Process.alive?(pid) do
          GenServer.reply(from, :ok)
          grant(%{st | waiting: q}, pid)
        else
          next(%{st | waiting: q})
        end

      {:empty, _} ->
        st
    end
  end

  defp drop(q, mref) do
    :queue.filter(
      fn
        {_, ^mref, timer} -> Process.cancel_timer(timer) && false
        _ -> true
      end,
      q
    )
  end

  defp jitter(lo, hi), do: lo + :rand.uniform(max(hi - lo, 1))
end
