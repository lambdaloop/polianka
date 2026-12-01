defmodule Polianka.Host.Listener do
  @moduledoc """
  Listens on the host link socket and hands each accepted connection to a `Polianka.Host.Conn`
  under `Polianka.Host.Conns`.

  Before binding, the socket's directory must be owned by this user with no group or other access
  (the `/tmp/polianka-host-<uid>` fallback is created 0700). A stale socket (nothing accepts on it)
  is removed; a live one means another hub owns the path, and the listener does not start (logged,
  `:ignore`), so the edge supervisor keeps running without the host link.
  """
  use GenServer
  require Logger

  alias Polianka.Host.Conn

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The path the running listener is bound to, or nil."
  @spec path() :: Path.t() | nil
  def path, do: :persistent_term.get({__MODULE__, :path}, nil)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    path = Keyword.fetch!(opts, :path)
    conns = Keyword.get(opts, :conns, Polianka.Host.Conns)

    with :ok <- ensure_dir(Path.dirname(path), Keyword.get(opts, :create_dir, false)),
         :ok <- clear_stale(path),
         {:ok, ls} <- listen(path) do
      File.chmod(path, 0o600)
      :persistent_term.put({__MODULE__, :path}, path)
      me = self()
      acceptor = spawn_link(fn -> accept_loop(ls, conns, me) end)
      Logger.info("host link: listening on #{path}")
      {:ok, %{ls: ls, path: path, acceptor: acceptor}}
    else
      {:error, reason} ->
        Logger.error("host link: not listening on #{path}: #{inspect(reason)}")
        :ignore
    end
  end

  @impl true
  def handle_info({:EXIT, pid, reason}, %{acceptor: pid} = st), do: {:stop, {:acceptor, reason}, st}
  def handle_info(_msg, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, st) do
    :gen_tcp.close(st.ls)
    if :persistent_term.get({__MODULE__, :path}, nil) == st.path, do: :persistent_term.erase({__MODULE__, :path})
    File.rm(st.path)
    :ok
  end

  defp accept_loop(ls, conns, owner) do
    case :gen_tcp.accept(ls) do
      {:ok, sock} ->
        hand_off(sock, conns)
        accept_loop(ls, conns, owner)

      {:error, :closed} ->
        exit(:normal)

      {:error, reason} ->
        Logger.warning("host link: accept failed: #{inspect(reason)}")
        accept_loop(ls, conns, owner)
    end
  end

  defp hand_off(sock, conns) do
    with {:ok, pid} <- DynamicSupervisor.start_child(conns, Conn),
         :ok <- :gen_tcp.controlling_process(sock, pid) do
      Conn.go(pid, sock)
    else
      err ->
        Logger.warning("host link: could not start a connection: #{inspect(err)}")
        :gen_tcp.close(sock)
    end
  end

  defp listen(path) do
    :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}, active: false, packet: :raw, backlog: 64])
  end

  @doc false
  # the socket directory: this user's, with no group or other access (`create` makes it 0700 first)
  def ensure_dir(dir, create) do
    with :ok <- if(create, do: make_dir(dir), else: :ok),
         {:ok, %File.Stat{type: :directory, uid: uid, mode: mode}} <- File.stat(dir) do
      cond do
        uid != my_uid() -> {:error, {:dir_not_owned, dir, uid}}
        Bitwise.band(mode, 0o077) != 0 -> {:error, {:dir_mode, dir, Integer.to_string(Bitwise.band(mode, 0o777), 8)}}
        true -> :ok
      end
    else
      {:ok, %File.Stat{type: type}} -> {:error, {:not_a_dir, dir, type}}
      {:error, reason} -> {:error, {:dir, dir, reason}}
    end
  end

  defp make_dir(dir) do
    case File.mkdir(dir) do
      :ok -> File.chmod(dir, 0o700)
      {:error, :eexist} -> :ok
      {:error, reason} -> {:error, {:mkdir, dir, reason}}
    end
  end

  # an old socket nobody accepts on is removed; a live one is someone else's
  defp clear_stale(path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        :ok

      {:ok, %File.Stat{type: :other}} ->
        case :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 1_000) do
          {:ok, s} ->
            :gen_tcp.close(s)
            {:error, {:in_use, path}}

          {:error, _} ->
            File.rm(path)
        end

      {:ok, %File.Stat{type: type}} ->
        {:error, {:not_a_socket, path, type}}

      {:error, reason} ->
        {:error, {:stat, path, reason}}
    end
  end

  @doc false
  def my_uid, do: File.stat!("/proc/self").uid
end
