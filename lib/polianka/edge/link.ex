defmodule Polianka.Edge.Link do
  @moduledoc """
  Edge side of the core link (spike: JSON lines over TCP; the product uses
  wss + wire.json). Every session event gets an edge sequence number and stays
  in the outbox until the core acks it, so a partition or reconnect loses
  nothing; the core dedupes by sequence. Sessions never wait on this process:
  publish is a cast and guards run locally.
  """
  use GenServer
  require Logger

  @heartbeat_ms 1_000
  @dead_after_ms 5_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  def publish(sid, ev), do: GenServer.cast(__MODULE__, {:publish, sid, ev})
  def outbox_size, do: GenServer.call(__MODULE__, :outbox_size, 5_000)
  def stats, do: GenServer.call(__MODULE__, :stats, 5_000)

  @impl true
  def init(opts) do
    st = %{edge: opts[:edge] || "edge1", host: opts[:host] || ~c"127.0.0.1", port: opts[:port], sock: nil, buf: "",
      seq: 0, outbox: :gb_trees.empty(), last_rx: 0, connects: 0, acked: 0}
    send(self(), :connect)
    :timer.send_interval(@heartbeat_ms, :heartbeat)
    {:ok, st}
  end

  @impl true
  def handle_cast({:publish, sid, ev}, st) do
    seq = st.seq + 1
    frame = %{t: "ev", seq: seq, sid: sid, ev: ev}
    st = %{st | seq: seq, outbox: :gb_trees.insert(seq, frame, st.outbox)}
    {:noreply, push(st, frame)}
  end

  @impl true
  def handle_call(:outbox_size, _f, st), do: {:reply, :gb_trees.size(st.outbox), st}
  def handle_call(:stats, _f, st), do: {:reply, %{seq: st.seq, outbox: :gb_trees.size(st.outbox), connects: st.connects, acked: st.acked, up: st.sock != nil}, st}

  @impl true
  def handle_info(:connect, %{sock: nil} = st) do
    case :gen_tcp.connect(st.host, st.port, [:binary, active: :once, nodelay: true, send_timeout: 2_000, send_timeout_close: true], 2_000) do
      {:ok, s} ->
        st = %{st | sock: s, buf: "", last_rx: now(), connects: st.connects + 1}
        st = push(st, %{t: "hello", edge: st.edge})
        Logger.info("edge link up (connect ##{st.connects}), resending #{:gb_trees.size(st.outbox)}")
        {:noreply, Enum.reduce(:gb_trees.values(st.outbox), st, &push(&2, &1))}
      _ ->
        Process.send_after(self(), :connect, 1_000)
        {:noreply, st}
    end
  end
  def handle_info(:connect, st), do: {:noreply, st}

  def handle_info(:heartbeat, %{sock: nil} = st), do: {:noreply, st}
  def handle_info(:heartbeat, st) do
    if now() - st.last_rx > @dead_after_ms do
      Logger.warning("edge link: no reply for #{@dead_after_ms} ms, reconnecting")
      {:noreply, down(st)}
    else
      {:noreply, push(st, %{t: "ping"})}
    end
  end

  def handle_info({:tcp, s, data}, %{sock: s} = st) do
    parts = String.split(st.buf <> data, "\n")
    st = Enum.reduce(Enum.drop(parts, -1), %{st | buf: List.last(parts), last_rx: now()}, &rx/2)
    if st.sock, do: :inet.setopts(st.sock, active: :once)
    {:noreply, st}
  end
  def handle_info({:tcp_closed, s}, %{sock: s} = st), do: {:noreply, down(st)}
  def handle_info({:tcp_error, s, _}, %{sock: s} = st), do: {:noreply, down(st)}
  def handle_info(_, st), do: {:noreply, st}

  defp rx("", st), do: st
  defp rx(line, st) do
    case JSON.decode(line) do
      {:ok, %{"t" => "ack", "seq" => n}} -> %{st | outbox: drop_upto(st.outbox, n), acked: max(st.acked, n)}
      _ -> st
    end
  end

  defp drop_upto(t, n) do
    case :gb_trees.is_empty(t) do
      true -> t
      false ->
        {k, _} = :gb_trees.smallest(t)
        if k <= n, do: drop_upto(:gb_trees.delete(k, t), n), else: t
    end
  end

  defp push(%{sock: nil} = st, _), do: st
  defp push(st, frame) do
    case :gen_tcp.send(st.sock, [JSON.encode!(frame), "\n"]) do
      :ok -> st
      _ -> down(st)
    end
  end

  defp down(%{sock: nil} = st), do: st
  defp down(st) do
    :gen_tcp.close(st.sock)
    Process.send_after(self(), :connect, 1_000)
    %{st | sock: nil}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
