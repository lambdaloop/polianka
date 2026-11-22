defmodule Polianka.Core.LinkListener do
  @moduledoc """
  Core side of the edge link (spike). Accepts edge connections, dedupes events
  by (edge, seq), appends them in sequence order to a per-session transcript
  file and acks the highest contiguous sequence.
  """
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    {:ok, l} = :gen_tcp.listen(opts[:port], [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    :ets.new(:core_seq, [:named_table, :public])
    dir = opts[:dir]
    File.mkdir_p!(dir)
    me = self()
    spawn_link(fn -> accept(l, dir, me) end)
    {:ok, %{dir: dir, dups: 0}}
  end

  @impl true
  def handle_call({:ev, edge, n, sid, ev}, _from, st) do
    last = case :ets.lookup(:core_seq, edge) do [{_, v}] -> v; [] -> 0 end
    cond do
      n == last + 1 ->
        record(st.dir, sid, ev)
        :ets.insert(:core_seq, {edge, n})
        {:reply, {:ack, n}, st}
      n <= last -> {:reply, {:ack, last}, %{st | dups: st.dups + 1}}
      true -> {:reply, :gap, st}
    end
  end

  defp accept(l, dir, owner) do
    {:ok, s} = :gen_tcp.accept(l)
    {:ok, pid} = Polianka.Bg.start("link_listener conn", fn -> receive(do: (:go -> conn(s, dir, "", nil))) end)
    :ok = :gen_tcp.controlling_process(s, pid)
    send(pid, :go)
    accept(l, dir, owner)
  end

  defp conn(s, dir, buf, edge) do
    case :gen_tcp.recv(s, 0, 30_000) do
      {:ok, data} ->
        parts = String.split(buf <> data, "\n")
        edge = Enum.reduce(Enum.drop(parts, -1), edge, fn l, e -> line(s, dir, l, e) end)
        conn(s, dir, List.last(parts), edge)
      _ -> :gen_tcp.close(s)
    end
  end

  defp line(_s, _dir, "", e), do: e
  defp line(s, _dir, l, edge) do
    case JSON.decode(l) do
      {:ok, %{"t" => "hello", "edge" => e}} -> e
      {:ok, %{"t" => "ping"}} -> :gen_tcp.send(s, ~s({"t":"pong"}\n)); edge
      {:ok, %{"t" => "ev", "seq" => n, "sid" => sid, "ev" => ev}} ->
        # One writer decides: after a partition the held old connections and
        # the new one flush at once, so a check-then-insert per connection races.
        case GenServer.call(__MODULE__, {:ev, edge, n, sid, ev}, 10_000) do
          {:ack, a} -> :gen_tcp.send(s, [JSON.encode!(%{t: "ack", seq: a}), "\n"])
          :gap -> :ok
        end
        edge
      _ -> edge
    end
  end

  defp record(dir, sid, %{"ev" => "text_delta", "text" => t}), do: File.write!(Path.join(dir, "#{sid}.txt"), t, [:append])
  defp record(dir, sid, %{"ev" => ev}), do: File.write!(Path.join(dir, "#{sid}.events"), ev <> "\n", [:append])
  defp record(_, _, _), do: :ok
end
