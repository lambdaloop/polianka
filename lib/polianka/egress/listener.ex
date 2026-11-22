defmodule Polianka.Egress.Listener do
  @moduledoc """
  One session's proxy: owns the Unix listen socket, a linked acceptor process,
  and bounded per-connection processes (`Polianka.Egress.Conn`). The GenServer
  only does bookkeeping; accept, DNS, connect and relay run elsewhere.
  """
  use GenServer, restart: :transient
  alias Polianka.Egress.Conn
  @vsn 1

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Current connection count."
  def count(pid), do: GenServer.call(pid, :count)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    sock = opts.sock
    File.mkdir_p!(Path.dirname(sock))
    _ = File.rm(sock)

    case :gen_tcp.listen(0, [:binary, ifaddr: {:local, String.to_charlist(sock)}, active: false, backlog: 128]) do
      {:ok, ls} ->
        File.chmod(sock, 0o600)

        cfg = %{
          policy: opts.policy,
          session: Map.get(opts, :session),
          on_event: Map.get(opts, :on_event, fn _ -> :ok end),
          idle_timeout: Map.get(opts, :idle_timeout, 300_000),
          connect_timeout: Map.get(opts, :connect_timeout, 10_000)
        }

        me = self()
        acceptor = spawn_link(fn -> accept_loop(ls, me) end)
        {:ok, %{ls: ls, sock: sock, acceptor: acceptor, conns: %{}, max: Map.get(opts, :max_conns, 64), cfg: cfg}}

      {:error, e} ->
        {:stop, {:listen, e}}
    end
  end

  defp accept_loop(ls, owner) do
    case :gen_tcp.accept(ls) do
      {:ok, s} ->
        :ok = :gen_tcp.controlling_process(s, owner)
        send(owner, {:accepted, s})
        accept_loop(ls, owner)

      {:error, :closed} ->
        exit(:normal)

      {:error, _} ->
        Process.sleep(50)
        accept_loop(ls, owner)
    end
  end

  @impl true
  def handle_call(:count, _from, st), do: {:reply, map_size(st.conns), st}

  @impl true
  def handle_info({:accepted, s}, st) do
    if map_size(st.conns) >= st.max do
      :gen_tcp.send(s, "HTTP/1.1 503 Too Many Connections\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
      :gen_tcp.close(s)
      {:noreply, st}
    else
      pid = spawn_link(fn -> receive do: (:go -> Conn.run(s, st.cfg)) end)
      :ok = :gen_tcp.controlling_process(s, pid)
      send(pid, :go)
      {:noreply, put_in(st.conns[pid], true)}
    end
  end

  def handle_info({:EXIT, pid, reason}, st) do
    cond do
      pid == st.acceptor -> {:stop, {:acceptor, reason}, st}
      Map.has_key?(st.conns, pid) -> {:noreply, %{st | conns: Map.delete(st.conns, pid)}}
      true -> {:stop, reason, st}
    end
  end

  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def code_change(_old, st, _extra), do: {:ok, st}

  @impl true
  def terminate(_r, st) do
    :gen_tcp.close(st.ls)
    _ = File.rm(st.sock)
    :ok
  end
end
