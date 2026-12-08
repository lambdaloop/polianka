defmodule Polianka.Records.Monitors.Server do
  @moduledoc """
  Runs `Polianka.Records.Monitors.run/1` every `:records_monitor_ms` (default 60 s) and on `run_now/1`, on the hub.

  Keeps the last result and a 24 h history (nonzero count per pass) in a public ETS table, so the page reads
  without a call, and broadcasts `{:monitors, result}` on `"records:monitors"` (the page also pulls on a timer).
  Each result also carries the slow-read summary of `slow.log` (`extras.slow`, every 10 minutes).

  Options: `:name`, `:interval_ms`, `:stores` (list or 0-arity fun; default hub + open topic stores),
  `:log` (breach file, default
  `<data_dir>/monitors.log`; `false` = memory only), `:keep_ms` (3 days), `:slow_dir` (default `:data_dir`),
  `:first_ms` (delay of the first pass, default 1 s), `:home` (see `Monitors.run/1`).

  Counts from topic nodes (answers I Q5): on a topic node (`:report` = `"node:<topic>"`, `:stores` = its store,
  `home: :topic`) each pass writes its counts and watched properties as the seen half of `monitor:node:<topic>`
  (`Monitors.report/3`), which `Polianka.Records.Link` pushes to the hub like any seen half the node writes. On the
  hub each pass wants that record for every topic node the hub link knows (`Monitors.want_report/2`; `:report_nodes`,
  a 0-arity fun returning topics, overrides `TopicLink.Hub.links/0`), so the link pulls it to the node; the hub pass
  then adds the node's counts to its rows. This server is the only writer of both halves.
  """

  use GenServer

  alias Polianka.Records.Monitors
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
    run_opts = if home = state.opts[:home], do: [{:home, home} | run_opts], else: run_opts
    want_reports(state.opts)
    r = Monitors.run(run_opts)
    report(state.opts, r)
    state = slow(state, now)
    Log.prune(state.keep, now)

    result =
      r
      |> Map.delete(:memo)
      |> Map.put(:extras, %{slow: state.slow})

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

  # topic node: the seen half of monitor:<owner> in the node store (no wanted yet = the hub has not asked: skip)
  defp report(opts, r) do
    with owner when is_binary(owner) <- opts[:report],
         [store | _] <- List.wrap(Keyword.get(opts, :stores)),
         {:error, why} when why != :no_wanted <- Monitors.report(store, owner, r) do
      require Logger
      Logger.warning("monitors report #{owner}: #{inspect(why, limit: 5)}")
    end

    :ok
  end

  # hub: one wanted monitor:node:<topic> per topic node the link knows (written once, then only read)
  defp want_reports(opts) do
    store = Keyword.get(opts, :report_store, Polianka.EventStore)

    if opts[:report] == nil and (is_pid(store) or Process.whereis(store)) do
      for t <- report_nodes(opts), is_binary(t), do: Monitors.want_report(store, "node:" <> t)
    end

    :ok
  end

  defp report_nodes(opts) do
    case Keyword.get(opts, :report_nodes) do
      f when is_function(f, 0) -> f.()
      nil -> if Process.whereis(Polianka.TopicLink.Hub), do: Map.keys(Polianka.TopicLink.Hub.links()), else: []
    end
  catch
    :exit, _ -> []
  end

  defp slow(%{slow_at: at} = state, now) when is_integer(at) and now - at < @slow_every, do: state

  defp slow(state, now) do
    dir = Keyword.get_lazy(state.opts, :slow_dir, fn -> config(:data_dir, nil) end)
    %{state | slow: Slow.summary(dir, @day, now), slow_at: now}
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

  defp config(key, default), do: Polianka.Config.get(key) || default
end
