defmodule Polianka.Topic.Warmer do
  @moduledoc """
  Boot warm-up: starts every known topic server in the background so their replays run
  before the first page load (a cold read otherwise times out and the home page shows no
  topics). Temporary, never blocks boot, does no file or git work; a failure only means
  topics start lazily on first read as before. Off with `config :polianka, warm_topics: false`.
  """
  require Logger

  def child_spec(_), do: %{id: __MODULE__, start: {Task, :start_link, [&run/0]}, restart: :temporary}

  def run do
    t0 = System.monotonic_time(:millisecond)

    tids =
      case Polianka.EventStore.Reader.q(Polianka.Topic.store_name(), "SELECT DISTINCT topic FROM events WHERE topic IS NOT NULL", [], 60_000) do
        {:ok, rows} -> Enum.map(rows, &hd/1)
        e -> Logger.warning("topic warm-up skipped: #{inspect(e)}") && []
      end

    tids
    |> Task.async_stream(&Polianka.Topic.ensure_started/1, max_concurrency: 4, timeout: 30_000, on_timeout: :kill_task)
    |> Stream.run()

    Logger.info("topic warm-up started #{length(tids)} topics in #{System.monotonic_time(:millisecond) - t0} ms")
  rescue
    e -> Logger.warning("topic warm-up failed: #{Exception.message(e)}")
  catch
    :exit, r -> Logger.warning("topic warm-up failed: #{inspect(r)}")
  end
end
