defmodule Polianka.Local.Listener do
  @moduledoc """
  Owns the listening socket. The runtime dir is created 0700 and the socket
  chmodded 0600 before the first accept, so only the edge's user can connect.
  A stale socket file is removed at start; an accept loop hands each client to
  a fresh `Polianka.Local.Conn` under the Conns DynamicSupervisor.
  """
  use GenServer
  require Logger

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  def path(pid), do: GenServer.call(pid, :path)

  @impl true
  def init(opts) do
    path = Keyword.get(opts, :path) || Polianka.Local.default_path()
    dir = Path.dirname(path)
    File.mkdir_p!(dir)
    :ok = File.chmod(dir, 0o700)
    if String.length(path) > 100, do: raise(ArgumentError, "socket path too long: #{path}")
    _ = File.rm(path)

    {:ok, ls} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}, active: false, packet: :raw, backlog: 64])
    :ok = File.chmod(path, 0o600)
    me = self()
    conn_opts = Keyword.take(opts, [:router, :max_line, :hello_ms, :max_out, :target_max_queue, :send_timeout])
    acceptor = spawn_link(fn -> accept(ls, opts[:conns], conn_opts, me) end)
    {:ok, %{ls: ls, path: path, acceptor: acceptor}}
  end

  @impl true
  def handle_call(:path, _f, st), do: {:reply, st.path, st}

  @impl true
  def terminate(_r, st) do
    :gen_tcp.close(st.ls)
    _ = File.rm(st.path)
  end

  defp accept(ls, conns, conn_opts, owner) do
    case :gen_tcp.accept(ls) do
      {:ok, s} ->
        case DynamicSupervisor.start_child(conns, {Polianka.Local.Conn, conn_opts}) do
          {:ok, pid} ->
            :ok = :gen_tcp.controlling_process(s, pid)
            Polianka.Local.Conn.go(pid, s)

          other ->
            Logger.warning("local: refusing connection: #{inspect(other)}")
            :gen_tcp.send(s, [JSON.encode!(%{t: "error", error: "too_many_connections"}), "\n"])
            :gen_tcp.close(s)
        end

        accept(ls, conns, conn_opts, owner)

      {:error, :closed} ->
        :ok

      {:error, why} ->
        exit({:accept, why})
    end
  end
end
