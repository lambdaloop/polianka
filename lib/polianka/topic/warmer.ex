defmodule Polianka.Topic.Warmer do
  @moduledoc """
  Background topic pre-warm. Topics start lazily on first demand (a page read, an ext
  hello, a command: `Polianka.Topic.ensure_started/2`); this task only pre-starts the rest so
  later first reads are fast, and stays out of the way of demand and of the single store
  writer:

    * it waits for boot to settle (the core indexes rebuilt, at most
      `settle_max_ms`) plus `settle_ms`;
    * most recently written topics first;
    * one at a time (`concurrency`), with a `gap_ms` pause between starts;
    * before each start it waits while any demand start is in flight
      (`Polianka.Topic.demand/0`) or the store's probe latency is above `busy_ms`
      (each wait bounded by `yield_max_ms`);
    * topics already running (started by demand) are skipped.

  Temporary, never blocks boot, does no file or git work. Off with
  `config :polianka, warm_topics: false`; options also from `config :polianka, Polianka.Topic.Warmer, [...]`.
  """
  require Logger

  alias Polianka.Topic.Owner

  @key {__MODULE__, :state}
  @defaults [concurrency: 1, settle_ms: 1_000, settle_max_ms: 120_000, gap_ms: 100, busy_ms: 1_000, yield_max_ms: 5_000]

  @doc """
  Warm-up progress: `%{started: ms | nil, done: n, total: n | nil, finished_at: ms | nil}`
  (system ms; `nil` total while the topic list loads). `nil` when warm-up never ran.
  """
  def state do
    case :persistent_term.get(@key, nil) do
      %{counter: c} = s when c != nil -> %{s | done: :counters.get(c, 1)}
      s -> s
    end
  end

  # progress lives in a counter: every :persistent_term.put makes the VM scan all processes for the old term
  defp bump do
    case :persistent_term.get(@key, nil) do
      %{counter: c} when c != nil -> :counters.add(c, 1, 1)
      _ -> :ok
    end
  end

  @doc "\"warming up N/M\" while running, nil otherwise."
  def label do
    case state() do
      %{finished_at: nil, done: d, total: t} -> "warming up #{d}/#{t || "?"}"
      _ -> nil
    end
  end

  @doc """
  True once boot warm-up is over, so background bulk readers of the store (search
  backfill, transcript indexing) can start without competing with
  topic replays for the single writer. Also true when no core tree runs (library use,
  tests) or warm-up is off.
  """
  def done? do
    cond do
      not Polianka.Config.get(:warm_topics) -> true
      Process.whereis(Polianka.Core.Supervisor) == nil -> true
      true -> match?(%{finished_at: f} when f != nil, state())
    end
  end

  @doc """
  Run `fun` (in the calling process's mailbox: sends `msg` to self) once `done?/0`,
  polling every `every` ms, at most `max_ms` (then runs anyway).
  """
  def after_warmup(msg, every \\ 1_000, max_ms \\ 120_000),
    do: after_warmup(msg, every, max_ms, System.monotonic_time(:millisecond))

  @doc false
  def after_warmup(msg, every, max_ms, t0) do
    if done?() or System.monotonic_time(:millisecond) - t0 >= max_ms,
      do: send(self(), msg),
      else: Process.send_after(self(), {__MODULE__, :wait, msg, every, max_ms, t0}, every)

    :ok
  end

  defp put(m), do: :persistent_term.put(@key, m)

  def child_spec(_), do: %{id: __MODULE__, start: {Task, :start_link, [&run/0]}, restart: :temporary}

  def run(opts \\ []) do
    opts = Keyword.merge(@defaults, Keyword.merge(Polianka.Config.module_opts(__MODULE__), opts))

    put(%{
      started: System.system_time(:millisecond),
      done: 0,
      total: nil,
      finished_at: nil,
      counter: :counters.new(1, [])
    })

    settle(opts)
    t0 = System.monotonic_time(:millisecond)

    tids =
      case opts[:topics] || recent_topics() do
        tids when is_list(tids) -> tids
        e -> Logger.warning("topic warm-up skipped: #{inspect(e)}") && []
      end

    put(%{state() | total: length(tids)})
    stats = warm_all(tids, opts)

    finish()

    Logger.info(
      "topic warm-up: #{length(tids)} topics in #{System.monotonic_time(:millisecond) - t0} ms after settling #{inspect(stats)}"
    )
  rescue
    e ->
      finish()
      Logger.warning("topic warm-up failed: #{Exception.message(e)}")
  catch
    :exit, r ->
      finish()
      Logger.warning("topic warm-up failed: #{inspect(r)}")
  end

  # one at a time by default: each replay is a run of store calls on the single writer
  defp warm_all(tids, opts) do
    start = Keyword.get(opts, :start, &Polianka.Topic.ensure_started(&1, warm: true))
    running? = Keyword.get(opts, :running?, &(Polianka.Topic.whereis(&1) != nil))

    tids
    |> Task.async_stream(
      fn tid ->
        cond do
          running?.(tid) ->
            :running

          not Owner.local?(tid) ->
            :skipped

          true ->
            yield(opts)
            r = start.(tid)
            Process.sleep(opts[:gap_ms])
            r
        end
      end,
      max_concurrency: opts[:concurrency],
      timeout: 120_000,
      on_timeout: :kill_task,
      ordered: false
    )
    |> Enum.map(fn r -> bump() && r end)
    |> Enum.frequencies_by(fn
      {:ok, :running} -> :already_running
      {:ok, :skipped} -> :not_local
      {:ok, {:ok, _}} -> :started
      _ -> :failed
    end)
  end

  # boot has settled once the core indexes are rebuilt from the store (the big boot-time store user)
  # or settle_max_ms passed
  defp settle(opts) do
    deadline = System.monotonic_time(:millisecond) + opts[:settle_max_ms]
    ready? = Keyword.get(opts, :ready?, &indexes_ready?/0)
    wait_until(ready?, deadline, 200)
    Process.sleep(opts[:settle_ms])
  end

  defp indexes_ready? do
    Process.whereis(Polianka.Core.Indexes) == nil or Polianka.Core.Indexes.ready?()
  end

  # demand first: wait while a page/hello/command is starting a topic or the store is slow
  defp yield(opts) do
    deadline = System.monotonic_time(:millisecond) + opts[:yield_max_ms]
    busy? = Keyword.get(opts, :busy?, fn -> Polianka.Topic.demand() > 0 or store_slow?(opts[:busy_ms]) end)
    wait_until(fn -> not busy?.() end, deadline, 100)
  end

  defp store_slow?(ms) do
    case Process.whereis(Polianka.EventStore.Watch) && Polianka.EventStore.Watch.state() do
      %{wedged: true} -> true
      %{latency_ms: l} when is_integer(l) -> l > ms
      _ -> false
    end
  catch
    _, _ -> false
  end

  defp wait_until(f, deadline, every) do
    cond do
      f.() -> :ok
      System.monotonic_time(:millisecond) >= deadline -> :timeout
      true -> Process.sleep(every) && wait_until(f, deadline, every)
    end
  end

  # every topic, most recently written first (the open tabs are most likely there):
  # one indexed tail lookup per topic, no scan of the events table
  @doc false
  def recent_topics do
    store = Polianka.Topic.store_name()
    alias Polianka.EventStore.Reader

    cutoff =
      DateTime.utc_now() |> DateTime.add(-Polianka.Config.get(:warm_recent_ms), :millisecond) |> DateTime.to_iso8601()

    with {:ok, rows} <- Reader.q(store, Reader.topics_sql(), [], 60_000) do
      rows
      |> Enum.map(&hd/1)
      |> Enum.filter(&touched_since?(store, &1, cutoff))
      |> Enum.map(fn tid ->
        case Reader.q(store, "SELECT rowid FROM events WHERE topic = ?1 ORDER BY seq DESC LIMIT 1", [tid], 10_000) do
          {:ok, [[r]]} -> {tid, r}
          _ -> {tid, 0}
        end
      end)
      |> Enum.sort_by(&elem(&1, 1), :desc)
      |> Enum.map(&elem(&1, 0))
    end
  end

  # only topics written inside the warm window: the newest event of a topic is its tail row
  defp touched_since?(store, tid, cutoff) do
    q = "SELECT received_at FROM events WHERE topic = ?1 ORDER BY seq DESC LIMIT 1"

    case Polianka.EventStore.Reader.q(store, q, [tid], 10_000) do
      {:ok, [[at]]} -> at >= cutoff
      _ -> false
    end
  end

  defp finish do
    s = state() || %{started: nil, done: 0, total: 0}
    put(s |> Map.merge(%{done: s.total || s.done, counter: nil, finished_at: System.system_time(:millisecond)}))
  end
end
