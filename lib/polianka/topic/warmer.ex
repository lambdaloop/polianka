defmodule Polianka.Topic.Warmer do
  @moduledoc """
  Boot warm-up: starts every known topic server in the background so their replays run
  before the first page load (a cold read otherwise times out and the home page shows no
  topics). Temporary, never blocks boot, does no file or git work; a failure only means
  topics start lazily on first read as before. Off with `config :polianka, warm_topics: false`.
  """
  require Logger

  @key {__MODULE__, :state}
  @concurrency 2

  @doc """
  Warm-up progress: `%{started: ms | nil, done: n, total: n | nil, finished_at: ms | nil}`
  (system ms; `nil` total while the topic list loads). `nil` when warm-up never ran.
  """
  def state, do: :persistent_term.get(@key, nil)

  @doc "\"warming up N/M\" while running, nil otherwise."
  def label do
    case state() do
      %{finished_at: nil, done: d, total: t} -> "warming up #{d}/#{t || "?"}"
      _ -> nil
    end
  end

  @doc """
  True once boot warm-up is over, so background bulk readers of the store (search
  backfill, transcript indexing, rollback catch-up) can start without competing with
  topic replays for the single writer. Also true when no core tree runs (library use,
  tests) or warm-up is off.
  """
  def done? do
    cond do
      not Application.get_env(:polianka, :warm_topics, true) -> true
      Process.whereis(Polianka.Core.Supervisor) == nil -> true
      true -> match?(%{finished_at: f} when f != nil, state())
    end
  end

  @doc """
  Run `fun` (in the calling process's mailbox: sends `msg` to self) once `done?/0`,
  polling every `every` ms, at most `max_ms` (then runs anyway).
  """
  def after_warmup(msg, every \\ 1_000, max_ms \\ 120_000), do: after_warmup(msg, every, max_ms, System.monotonic_time(:millisecond))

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
    t0 = System.monotonic_time(:millisecond)
    start = Keyword.get(opts, :start, &Polianka.Topic.ensure_started/1)
    put(%{started: System.system_time(:millisecond), done: 0, total: nil, finished_at: nil})

    tids =
      case opts[:topics] || Polianka.EventStore.Reader.q(Polianka.Topic.store_name(), "SELECT DISTINCT topic FROM events WHERE topic IS NOT NULL", [], 60_000) do
        tids when is_list(tids) -> tids
        {:ok, rows} -> Enum.map(rows, &hd/1)
        e -> Logger.warning("topic warm-up skipped: #{inspect(e)}") && []
      end

    put(%{state() | total: length(tids)})

    # 2 at a time: each replay is a run of store calls on the single writer, more just queue there
    tids
    |> Task.async_stream(start, max_concurrency: Keyword.get(opts, :concurrency, @concurrency), timeout: 60_000, on_timeout: :kill_task, ordered: false)
    |> Stream.each(fn _ -> put(%{state() | done: state().done + 1}) end)
    |> Stream.run()

    finish()

    Logger.info("topic warm-up started #{length(tids)} topics in #{System.monotonic_time(:millisecond) - t0} ms")
  rescue
    e -> finish(); Logger.warning("topic warm-up failed: #{Exception.message(e)}")
  catch
    :exit, r -> finish(); Logger.warning("topic warm-up failed: #{inspect(r)}")
  end

  defp finish do
    put(Map.put(state() || %{started: nil, done: 0, total: 0}, :finished_at, System.system_time(:millisecond)))
  end
end
