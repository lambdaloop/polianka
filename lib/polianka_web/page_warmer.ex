defmodule PoliankaWeb.PageWarmer do
  @moduledoc """
  Fills the page memos (session cards, topic header, report) for the busiest sessions once the topic
  store is warm, so the first visit after a boot or deploy is as fast as a repeat visit.
  Best effort: every step is guarded, a failure only leaves that page cold.
  """
  use GenServer
  alias Polianka.Topic.Warmer
  alias PoliankaWeb.Components.Data

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map)
  @vsn 1

  defmodule State do
    @moduledoc false
    # ov_task: the running overviews task, nil when none
    defstruct ov_task: nil
  end

  @topics 6
  @per_topic 3
  @ov_every_ms 10 * 60_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    Warmer.after_warmup(:warm)
    {:ok, %State{}}
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, if(is_struct(st, State), do: st, else: struct(State, st))}

  @impl true
  def handle_info(:warm, st) do
    Task.Supervisor.start_child(Polianka.Tasks, fn -> run() end)
    send(self(), :overviews)
    {:noreply, st}
  end

  # every topic's Overview: auto themes, then thread descriptions, in the background (not only on a view)
  def handle_info(:overviews, st) do
    if st.ov_task == nil or not Process.alive?(st.ov_task) do
      {:ok, pid} = Task.Supervisor.start_child(Polianka.Tasks, fn -> overviews() end)
      Process.send_after(self(), :overviews, @ov_every_ms)
      {:noreply, %{st | ov_task: pid}}
    else
      Process.send_after(self(), :overviews, @ov_every_ms)
      {:noreply, st}
    end
  end

  def handle_info({Polianka.Topic.Warmer, :wait, msg, every, max, t0}, st) do
    Warmer.after_warmup(msg, every, max, t0)
    {:noreply, st}
  end

  def handle_info(_, st), do: {:noreply, st}

  @doc false
  def run do
    t0 = System.monotonic_time(:millisecond)

    topics = safe(fn -> Warmer.recent_topics() end, [])
    topics = if is_list(topics), do: topics, else: []

    n =
      for tid <- Enum.take(topics, @topics), nid <- pick(tid) do
        warm(:session, nid)
        warm(:report, nid)
      end

    require Logger
    Logger.info("page warm-up: #{length(n)} sessions in #{System.monotonic_time(:millisecond) - t0} ms")
    :ok
  end

  @doc "Build every topic's Overview once: regroup themes (waits for the model), then start missing descriptions."
  def overviews do
    tids =
      safe(
        fn ->
          case PoliankaWeb.Read.topics() do
            {:ok, l} -> l |> Enum.reject(&archived?/1) |> Enum.map(&(&1[:id] || &1["id"] || &1[:tid]))
            _ -> []
          end
        end,
        []
      )

    for tid <- tids, is_binary(tid) do
      safe(fn -> overview(tid) end, :ok)
    end

    :ok
  end

  # an archived topic is dormant: warming its overview would only start its idle server
  @doc false
  def archived?(row), do: (row[:archived] || row["archived"]) in [1, true]

  @doc "One topic's Overview warm-up (see `overviews/0`)."
  def overview(tid) do
    mgr =
      case safe(fn -> Data.read(:topic, [tid, [slim: true]]) end, nil) do
        {:ok, %{manager: m}} -> m
        _ -> nil
      end

    ov = PoliankaWeb.TopicLive.compute_ov(PoliankaWeb.HomeLive.Pages.read_mod(), tid, mgr, sync: true)
    # the regroup may have changed the threads: build once more with the new themes, then describe
    ov = PoliankaWeb.TopicLive.compute_ov(PoliankaWeb.HomeLive.Pages.read_mod(), tid, mgr) || ov

    if is_map(ov) and is_list(ov[:threads]),
      do: PoliankaWeb.TopicLive.ThreadDesc.ensure(tid, ov.threads, self(), sync: true)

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
    case safe(fn -> Data.read(:topic, [tid, [slim: true]]) end, nil) do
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
