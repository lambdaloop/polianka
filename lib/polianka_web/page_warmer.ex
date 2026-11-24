defmodule PoliankaWeb.PageWarmer do
  @moduledoc """
  Fills the page memos (session cards, topic header, report) for the busiest sessions once the topic
  store is warm, so the first visit after a boot or deploy is as fast as a repeat visit.
  Best effort: every step is guarded, a failure only leaves that page cold.
  """
  use GenServer
  alias PoliankaWeb.Components.Data

  @topics 6
  @per_topic 3

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    Polianka.Topic.Warmer.after_warmup(:warm)
    {:ok, %{}}
  end

  @impl true
  def handle_info(:warm, st) do
    Task.Supervisor.start_child(Polianka.Tasks, fn -> run() end)
    {:noreply, st}
  end

  def handle_info({Polianka.Topic.Warmer, :wait, msg, every, max, t0}, st) do
    Polianka.Topic.Warmer.after_warmup(msg, every, max, t0)
    {:noreply, st}
  end

  def handle_info(_, st), do: {:noreply, st}

  @doc false
  def run do
    t0 = System.monotonic_time(:millisecond)

    n =
      for tid <- Enum.take(safe(fn -> Polianka.Topic.Warmer.recent_topics() end, []), @topics), nid <- pick(tid) do
        warm(:session, nid)
        warm(:report, nid)
      end

    require Logger
    Logger.info("page warm-up: #{length(n)} sessions in #{System.monotonic_time(:millisecond) - t0} ms")
    :ok
  end

  @doc "Fills one page's caches: `:session` (chat cards, header) or `:report`."
  def warm(:session, nid), do: safe(fn -> PoliankaWeb.SessionLive.warm(nid) end, :ok)

  def warm(:report, nid) do
    safe(
      fn ->
        PoliankaWeb.SessionLive.memo({:report, nid}, fn -> PoliankaWeb.HomeLive.Pages.read(:report, [nid]) end,
          scope: &report_topic/1
        )
      end,
      :ok
    )
  end

  @doc "The topic id of a report read result (the cache scope)."
  def report_topic({:ok, %{} = r}), do: r |> Map.get(:topic, Map.get(r, "topic")) |> then(&if(is_binary(&1), do: &1))
  def report_topic(_), do: nil

  # the topic's manager first, then its most recently active sessions
  defp pick(tid) do
    case safe(fn -> Data.read(:topic, [tid]) end, nil) do
      {:ok, %{sessions: ss, manager: m}} ->
        recent =
          ss
          |> Enum.sort_by(&(&1["last_activity_at"] || ""), :desc)
          |> Enum.map(& &1["id"])

        Enum.take(Enum.uniq(Enum.reject([m | recent], &is_nil/1)), @per_topic)

      _ ->
        []
    end
  end

  defp safe(f, default) do
    f.()
  rescue
    _ -> default
  catch
    _, _ -> default
  end
end
