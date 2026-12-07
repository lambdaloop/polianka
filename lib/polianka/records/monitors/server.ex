defmodule Polianka.Records.Monitors.Server do
  @moduledoc """
  Runs `Polianka.Records.Monitors.run/1` every `:records_monitor_ms` (default 60 s) and on `run_now/1`, on the hub.

  Keeps the last result and a 24 h history (nonzero count per pass) in a public ETS table, so the page reads
  without a call, and broadcasts `{:monitors, result}` on `"records:monitors"` (the page also pulls on a timer).
  Each result also carries the switch table of the hub store with shadow reports for kinds in shadow or new mode
  (`extras.switches`), the rollback flag and the slow-read summary of `slow.log` (every 10 minutes).

  Options: `:name`, `:interval_ms`, `:stores` (list or 0-arity fun; default hub + open topic stores),
  `:switch_store` (default `Polianka.EventStore` when running), `:log` (breach file, default
  `<data_dir>/monitors.log`; `false` = memory only), `:keep_ms` (3 days), `:slow_dir` (default `:data_dir`),
  `:first_ms` (delay of the first pass, default 1 s).
  """

  use GenServer

  alias Polianka.Records.{Monitors, Shadow, Switch}
  alias Polianka.Records.Monitors.{Log, Slow}

  @table :polianka_records_monitors
  @topic "records:monitors"
  @day 86_400_000
  @slow_every 600_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The last result (nil before the first pass or when the server is not running)."
  def result do
    case :ets.whereis(@table) do
      :undefined ->
        nil

      _ ->
        case :ets.lookup(@table, :result) do
          [{:result, r}] -> r
          [] -> nil
        end
    end
  end

  @doc "24 h history, oldest first: `[{at_ms, nonzero_props_count, total_count}]`."
  def history do
    if :ets.whereis(@table) == :undefined, do: [], else: Enum.flat_map(:ets.lookup(@table, :history), &elem(&1, 1))
  end

  @doc "Run a pass now and return its result."
  def run_now(server \\ __MODULE__, timeout \\ 30_000), do: GenServer.call(server, :run, timeout)

  @doc "The PubSub topic of the results."
  def topic, do: @topic

  @impl true
  def init(opts) do
    if :ets.whereis(@table) == :undefined, do: :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    keep = Keyword.get(opts, :keep_ms, 3 * @day)
    :ok = Log.open(log_file(opts), keep)
    Process.send_after(self(), :tick, Keyword.get(opts, :first_ms, 1_000))
    {:ok, %{opts: opts, keep: keep, memo: %{}, history: [], slow: %{}, slow_at: nil}}
  end

  @impl true
  def handle_call(:run, _from, state) do
    {r, state} = pass(state)
    {:reply, r, state}
  end

  @impl true
  def handle_info(:tick, state) do
    {_, state} = pass(state)
    Process.send_after(self(), :tick, interval(state.opts))
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_cast({:log_line, line}, state) do
    Log.write(line)
    {:noreply, state}
  end

  defp pass(state) do
    now = System.system_time(:millisecond)
    run_opts = [now: now, memo: state.memo] ++ stores_opt(state.opts)
    r = Monitors.run(run_opts)
    state = slow(state, now)
    Log.prune(state.keep, now)

    result =
      r
      |> Map.delete(:memo)
      |> Map.put(:extras, %{switches: switches(state.opts), rollback: rollback?(), slow: state.slow})

    point = {now, length(Monitors.nonzero(result)), Enum.sum(Enum.map(result.rows, & &1.count))}
    history = Enum.drop_while(state.history ++ [point], fn {at, _, _} -> at < now - @day end)
    :ets.insert(@table, [{:result, result}, {:history, history}])
    _ = Polianka.PubSubSafe.broadcast(@topic, {:monitors, result})
    {result, %{state | memo: r.memo, history: history}}
  rescue
    e ->
      require Logger
      Logger.warning("monitors pass failed: " <> Exception.message(e))
      {result(), state}
  catch
    # a store that does not answer (call timeout, dead topic node) must not take the server down
    kind, why ->
      require Logger
      Logger.warning("monitors pass failed: #{kind} #{inspect(why, limit: 5)}")
      {result(), state}
  end

  defp slow(%{slow_at: at} = state, now) when is_integer(at) and now - at < @slow_every, do: state

  defp slow(state, now) do
    dir = Keyword.get_lazy(state.opts, :slow_dir, fn -> config(:data_dir, nil) end)
    %{state | slow: Slow.summary(dir, @day, now), slow_at: now}
  end

  defp hub_store, do: if(Process.whereis(Polianka.EventStore), do: Polianka.EventStore)

  defp switches(opts) do
    store = Keyword.get_lazy(opts, :switch_store, &hub_store/0)

    if store do
      for {topic, kinds} <- Switch.table(store), {kind, mode} <- kinds do
        shadow = if mode in ["shadow", "new"], do: Shadow.report(kind, topic)
        %{topic: topic, kind: kind, mode: mode, applied: Switch.applied?(store, kind, topic), shadow: shadow}
      end
      |> Enum.sort_by(&{&1.topic, &1.kind})
    else
      []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  defp stores_opt(opts) do
    case Keyword.get(opts, :stores) do
      nil -> []
      f when is_function(f, 0) -> [stores: f.()]
      l when is_list(l) -> [stores: l]
    end
  end

  defp log_file(opts) do
    case Keyword.get(opts, :log) do
      false -> nil
      nil -> if dir = config(:data_dir, nil), do: Path.join(dir, "monitors.log")
      file -> file
    end
  end

  defp interval(opts), do: Keyword.get_lazy(opts, :interval_ms, fn -> config(:records_monitor_ms, 60_000) end)

  defp rollback? do
    Switch.rollback?()
  rescue
    _ -> false
  end

  defp config(key, default) do
    Polianka.Config.get(key) || default
  rescue
    _ -> default
  end
end
