defmodule PoliankaWeb.Sidebar.Fill do
  @moduledoc """
  Refills the shared sidebar copy in a task. A fill took about 2 s on a busy topic; run in the LiveView
  process it blocked every click and patch on the page. A stale copy on a connected page starts a fill
  and the page keeps its copy until the fill ends, then the task sends `:side_reload` to the page and
  `{:side_filled, page_pid}` on `topic/0`, so pages whose own refresh met the lock read the new copy too.
  """

  @lock_ms 10_000

  @doc "The PubSub topic a finished fill is announced on."
  def topic, do: "side_filled"

  @doc """
  Reads the copy now when it is fresh, the page is not connected, or the cache table is missing.
  A stale or missing copy on a connected page starts a refill and returns the page unchanged.
  `fill` refills the copy; `load` reads it into the page.
  """
  def refresh(s, table, max_age, fill, load) do
    at = copy_at(table)

    if Phoenix.LiveView.connected?(s) and at != :missing and (is_nil(at) or now() - at > max_age) do
      start(table, fill)
      s
    else
      load.(s)
    end
  end

  # the copy's timestamp: nil when the table has no copy yet, :missing when the table does not exist
  defp copy_at(table) do
    case :ets.lookup(table, :side) do
      [{_, at, _}] -> at
      _ -> nil
    end
  rescue
    ArgumentError -> :missing
  end

  # one fill at a time: a lock row, expired after @lock_ms if a fill dies
  defp start(table, fill) do
    now = now()

    unless locked?(table, now) do
      :ets.insert(table, {:side_fill, now})
      pid = self()

      Task.Supervisor.start_child(Polianka.Tasks, fn ->
        try do
          fill.()
        after
          :ets.delete(table, :side_fill)
        end

        send(pid, :side_reload)
        if Process.whereis(Polianka.PubSub), do: Phoenix.PubSub.broadcast(Polianka.PubSub, topic(), {:side_filled, pid})
      end)
    end

    :ok
  end

  defp locked?(table, now) do
    case :ets.lookup(table, :side_fill) do
      [{_, at}] -> now - at <= @lock_ms
      _ -> false
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
