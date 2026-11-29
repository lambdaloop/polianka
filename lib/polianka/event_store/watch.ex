defmodule Polianka.EventStore.Watch do
  @moduledoc """
  Store watchdog. Every `every_ms` (5 s) it times a trivial read through the store
  writer with a short timeout. Two misses in a row mark the store wedged: /health
  reports `ok: false` with what the writer is doing (current function, queue length),
  and a warning is logged once per state change, so a stuck core is visible instead
  of /health saying ok while every page comes back empty.

  `state/0` reads `:persistent_term` (no call into this process).
  """
  use GenServer
  require Logger

  @key {__MODULE__, :state}
  @vsn 2

  defmodule State do
    @moduledoc false
    # vsn 2: struct (vsn 1 was a plain map with the same keys)
    @enforce_keys [:store, :every, :timeout]
    defstruct [:store, :every, :timeout, misses: 0, wedged: false]
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Latest probe: `%{wedged, misses, latency_ms, last_ok_at, writer}`."
  def state, do: :persistent_term.get(@key, %{wedged: false, misses: 0, latency_ms: nil, last_ok_at: nil, writer: nil})

  @impl true
  def init(opts) do
    st = %State{
      store: Keyword.get(opts, :store, Polianka.EventStore),
      every: Keyword.get(opts, :every_ms, 5_000),
      timeout: Keyword.get(opts, :timeout_ms, 3_000)
    }

    send(self(), :probe)
    {:ok, st}
  end

  @impl true
  def handle_info(:probe, st) do
    Process.send_after(self(), :probe, st.every)
    spawn_probe(st)
    {:noreply, st}
  end

  def handle_info({:probed, {:ok, _}, ms}, st) do
    if st.wedged, do: Logger.warning("store recovered (probe #{ms} ms)")

    publish_ok(st, ms)

    {:noreply, %{st | misses: 0, wedged: false}}
  end

  def handle_info({:probed, err, ms}, st), do: {:noreply, record_miss(st, err, ms)}

  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  # The probe runs in its own process so a hung store never blocks this one.
  defp spawn_probe(st) do
    parent = self()

    spawn(fn ->
      t0 = System.monotonic_time(:millisecond)
      # probes the writer itself (reads go to the read pool)
      r = Polianka.EventStore.call(st.store, {:q, "SELECT 1", []}, st.timeout)
      send(parent, {:probed, r, System.monotonic_time(:millisecond) - t0})
    end)
  end

  defp record_miss(st, err, ms) do
    misses = st.misses + 1
    wedged = misses >= 2
    writer = writer_info(st.store)

    if wedged and not st.wedged,
      do: Logger.error("store wedged: #{misses} probes failed (#{inspect(err)}), writer #{inspect(writer)}")

    prev = state()
    publish(%{wedged: wedged, misses: misses, latency_ms: ms, last_ok_at: prev.last_ok_at, writer: writer})
    %{st | misses: misses, wedged: wedged}
  end

  defp publish(m) do
    Process.put(:published_at, System.monotonic_time(:millisecond))
    :persistent_term.put(@key, m)
  end

  # every :persistent_term replacement makes the VM scan all processes, so a healthy store
  # republishes at most once a minute (a recovery from wedged publishes at once)
  @ok_every_ms 60_000
  defp publish_ok(st, ms) do
    now = System.monotonic_time(:millisecond)

    # monotonic time may be negative: a missing :published_at must not be compared as a number
    last = Process.get(:published_at)

    if st.wedged or st.misses > 0 or is_nil(last) or now - last >= @ok_every_ms do
      publish(%{
        wedged: false,
        misses: 0,
        latency_ms: ms,
        last_ok_at: DateTime.utc_now() |> DateTime.to_iso8601(),
        writer: nil
      })
    end
  end

  defp writer_info(store) do
    with pid when is_pid(pid) <- GenServer.whereis(store),
         info when is_list(info) <- Process.info(pid, [:current_function, :message_queue_len]) do
      %{current: inspect(info[:current_function]), queue: info[:message_queue_len]}
    else
      _ -> %{current: "not running", queue: 0}
    end
  end
end
