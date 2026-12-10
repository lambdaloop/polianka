defmodule Polianka.Machine.Pages.Readers do
  @moduledoc """
  The topics this machine homes (`Polianka.Machine.Pages`). Owns one public ETS table: `{{:db, topic}, path}` per
  homed topic's `topic.db` (found by a stat, never opened), the session -> topic cache `{{:nid, nid}, topic, at}`
  and the `serves?` cache. Every `rescan_ms` (5 s) it adds each new `<topics_dir>/<id>/topic.db`,
  drops the topics that went away (released, moved) with everything cached for them, sweeps expired session
  misses (at most #{10_000} sessions cached), and rewrites the page address file (`Pages.publish/1`: its mtime is
  this agent's heartbeat).

  Every `hint_ms` (100 ms) it asks the node of each homed topic an open page watches (a subscriber on
  `Pages.hint_topic/1`) for its view seq and last event seq (`Pages.call/3`, `:mark`) and broadcasts
  `{:page_tick, :hint, topic}` when they moved (and `{:machine_hint, topic}` on `Pages.any_hint_topic/0`: while
  that has a subscriber, every homed topic is polled). A failed ask other than a node that is down is logged. Page reads
  never call this process.
  """
  use GenServer

  require Logger

  alias Polianka.Machine.Pages

  @table :polianka_machine_pages
  @max_nids 10_000
  @miss_ms 5_000
  # a rescan lists the topics dir and reads one pid file per topic
  @rescan_ms 15_000

  def table, do: @table

  @doc "The most sessions the session -> topic cache holds."
  def max_nids, do: @max_nids

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The host the readers were started for (tests), or nil."
  def host do
    case :ets.whereis(@table) != :undefined && :ets.lookup(@table, :host) do
      [{:host, h}] -> h
      _ -> nil
    end
  end

  @doc "Rescan the topics dir now (tests, and after a topic is started or released)."
  def rescan(server \\ __MODULE__), do: GenServer.call(server, :rescan, @rescan_ms)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    :ets.insert(@table, {:host, opts[:host]})

    st = %{
      dir: Keyword.fetch!(opts, :topics_dir),
      every: Keyword.get(opts, :rescan_ms, 5_000),
      hint_ms: Keyword.get(opts, :hint_ms, Polianka.Config.get(:machine_pages_hint_ms)),
      seqs: %{}
    }

    send(self(), :hint)
    {:ok, st |> scan() |> tick()}
  end

  @impl true
  def handle_call(:rescan, _from, st), do: {:reply, :ok, scan(st)}

  @impl true
  def handle_info(:rescan, st), do: {:noreply, st |> scan() |> tick()}

  def handle_info(:hint, st) do
    Process.send_after(self(), :hint, st.hint_ms)
    {:noreply, hint(st)}
  end

  @impl true
  def terminate(_why, st) do
    # the endpoint is gone: the topic nodes stop naming this machine as their page address
    File.rm(Pages.address_file(st.dir))
    :ok
  end

  defp scan(st) do
    found = MapSet.new(homed(st.dir))
    known = for {{:db, t}, _} <- :ets.tab2list(@table), into: MapSet.new(), do: t

    for t <- known, not MapSet.member?(found, t) do
      :ets.delete(@table, {:db, t})
      :ets.match_delete(@table, {{:nid, :_}, t, :_})
      :ets.delete(@table, {:serves, t})
    end

    for t <- found,
        not MapSet.member?(known, t),
        do: :ets.insert(@table, {{:db, t}, Path.join([st.dir, t, "topic.db"])})

    sweep()
    Pages.publish(st.dir)
    %{st | seqs: Map.take(st.seqs, MapSet.to_list(found))}
  end

  @doc false
  # expired misses go; past the bound the whole session cache goes (it refills from topic.db on the next reads)
  def sweep do
    old = System.monotonic_time(:millisecond) - @miss_ms
    :ets.select_delete(@table, [{{{:nid, :_}, nil, :"$1"}, [{:<, :"$1", old}], [true]}])

    if :ets.select_count(@table, [{{{:nid, :_}, :_, :_}, [], [true]}]) > @max_nids,
      do: :ets.match_delete(@table, {{:nid, :_}, :_, :_})
  end

  # the view seq of each watched topic; a move since the last poll is broadcast (a page pulls on it). Topics no
  # longer watched drop out, so a page opened later gets a first-poll hint again.
  defp hint(st) do
    any = watched?(:any)

    seqs =
      for t <- Pages.topics(), any or watched?(t), into: %{} do
        n =
          case Pages.call(t, :mark) do
            {:ok, {_, _} = n} ->
              n

            {:error, why} ->
              Pages.log(t, why)
              st.seqs[t]
          end

        # also the first poll of a newly watched topic: a record stored between a page's cursor start and this
        # poll would otherwise wait for the page's slow tick
        if n != st.seqs[t], do: announce(t, any)

        {t, n}
      end

    %{st | seqs: seqs}
  catch
    kind, why ->
      Logger.warning("machine pages: hint poll failed: #{Exception.format(kind, why) |> String.slice(0, 500)}")
      st
  end

  defp announce(t, any) do
    Phoenix.PubSub.broadcast(Polianka.PubSub, Pages.hint_topic(t), {:page_tick, :hint, t})
    if any, do: Phoenix.PubSub.broadcast(Polianka.PubSub, Pages.any_hint_topic(), {:machine_hint, t})
  end

  defp watched?(t),
    do: Process.whereis(Polianka.PubSub) != nil and Registry.lookup(Polianka.PubSub, key(t)) != []

  defp key(:any), do: Pages.any_hint_topic()
  defp key(t), do: Pages.hint_topic(t)

  # one timer at a time: a `rescan/1` call scans without arming another
  defp tick(st) do
    Process.send_after(self(), :rescan, st.every)
    st
  end

  defp homed(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.filter(names, &File.regular?(Path.join([dir, &1, "topic.db"])))
      {:error, _} -> []
    end
  end
end
