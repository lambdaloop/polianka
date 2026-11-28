defmodule Polianka.Egress.Listener do
  @moduledoc """
  One session's proxy: owns the Unix listen socket, a linked acceptor process,
  and bounded per-connection processes (`Polianka.Egress.Conn`). The GenServer
  only does bookkeeping; accept, DNS, connect and relay run elsewhere.
  """
  use GenServer, restart: :transient
  alias Polianka.Egress.{Conn, Policy}

  @deny_window 600_000
  @once_ttl 600_000
  @topic_ttl 86_400_000
  @vsn 3

  # vsn 3: struct (vsn 2 was a plain map with the same fields)
  defmodule State do
    @moduledoc false
    @enforce_keys [:ls, :sock, :acceptor, :cfg]
    defstruct [:ls, :sock, :acceptor, :cfg, conns: %{}, max: 64, grants: %{}, denied: %{}, deny_window: 600_000]
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Add a grant to a running listener. `g`: `:id`, `:host` (exact or `"*.suffix"`), `:port` (443),
  `:scope` (`:once` | `:topic`), `:ttl_ms` (once 10 min, topic 24 h), `:max_conns` (once 1, topic
  unlimited). Expired or used-up grants vanish. A session's declared egress hosts reach the listener
  as `policy.grants` at start (`Polianka.Egress.start_session/1`); nothing else grants at runtime.
  """
  def grant(pid, g), do: GenServer.call(pid, {:grant, g}, 5_000)
  def revoke(pid, id), do: GenServer.call(pid, {:revoke, id}, 5_000)
  @doc "Live (unexpired, unused) grants."
  def grants(pid), do: GenServer.call(pid, :grants, 5_000)

  @doc false
  def normalize_grant(g) do
    g = Map.new(g)
    scope = Map.get(g, :scope, :once)
    if scope not in [:once, :topic], do: raise(ArgumentError, "bad scope #{inspect(scope)}")
    {kind, name, ports} = Policy.parse_entry(Map.fetch!(g, :host))
    # "host:8080" names its port; without one (and no :port) a grant is for 443
    port = Map.get(g, :port) || explicit_port(Map.fetch!(g, :host), ports)
    ttl = Map.get(g, :ttl_ms, if(scope == :once, do: @once_ttl, else: @topic_ttl))
    left = Map.get(g, :max_conns, if(scope == :once, do: 1, else: :infinity))

    %{
      id: Map.get_lazy(g, :id, fn -> "g#{System.unique_integer([:positive])}" end),
      entry: {kind, name, [port]},
      host: Map.fetch!(g, :host),
      port: port,
      scope: scope,
      expires: now() + ttl,
      left: left
    }
  end

  defp explicit_port(host, [port]) do
    if Regex.match?(~r/:\d+\s*$/, host), do: port, else: 443
  end

  defp explicit_port(_host, _ports), do: 443

  defp now, do: System.monotonic_time(:millisecond)

  defp prune(st) do
    t = now()
    %{st | grants: Map.reject(st.grants, fn {_, g} -> g.expires <= t or g.left == 0 end)}
  end

  @doc "Current connection count."
  def count(pid), do: GenServer.call(pid, :count, 5_000)

  @doc false
  def ignore_event(_), do: :ok

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    if sess = Map.get(opts, :session), do: Registry.register(Polianka.Egress.Registry, sess, nil)
    sock = opts.sock
    File.mkdir_p!(Path.dirname(sock))
    _ = File.rm(sock)

    case :gen_tcp.listen(0, [:binary, ifaddr: {:local, String.to_charlist(sock)}, active: false, backlog: 128]) do
      {:ok, ls} -> {:ok, listening(opts, ls, sock)}
      {:error, e} -> {:stop, {:listen, e}}
    end
  end

  defp listening(opts, ls, sock) do
    File.chmod(sock, 0o600)

    cfg = %{
      policy: opts.policy,
      session: Map.get(opts, :session),
      on_event: Map.get(opts, :on_event, &__MODULE__.ignore_event/1),
      idle_timeout: Map.get(opts, :idle_timeout, 300_000),
      connect_timeout: Map.get(opts, :connect_timeout, 10_000),
      listener: self()
    }

    grants =
      for raw <- opts.policy.grants, g = normalize_grant(Map.put_new(raw, :scope, :topic)), into: %{}, do: {g.id, g}

    me = self()
    acceptor = spawn_link(fn -> accept_loop(ls, me) end)

    %State{
      ls: ls,
      sock: sock,
      acceptor: acceptor,
      max: Map.get(opts, :max_conns, 64),
      cfg: cfg,
      grants: grants,
      deny_window: Map.get(opts, :deny_window, @deny_window)
    }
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

  def handle_call({:grant, g}, _from, st) do
    g = normalize_grant(g)
    {:reply, {:ok, g.id}, put_in(prune(st).grants[g.id], g)}
  end

  def handle_call({:revoke, id}, _from, st), do: {:reply, :ok, %{prune(st) | grants: Map.delete(st.grants, id)}}

  def handle_call(:grants, _from, st) do
    st = prune(st)
    {:reply, Map.values(st.grants), st}
  end

  # Consume one connection from the first matching grant.
  def handle_call({:use_grant, host, port}, _from, st) do
    st = prune(st)

    case Enum.find(st.grants, fn {_, g} -> Policy.entry_match?(g.entry, host, port) end) do
      nil ->
        {:reply, :none, st}

      {id, g} ->
        left = if g.left == :infinity, do: :infinity, else: g.left - 1
        {:reply, {:ok, id}, prune(put_in(st.grants[id], %{g | left: left}))}
    end
  end

  # At most one deny event per host per window.
  def handle_call({:deny_note, host}, _from, st) do
    t = now()

    case st.denied do
      %{^host => last} when t - last < st.deny_window -> {:reply, false, st}
      d -> {:reply, true, %{st | denied: Map.put(Map.reject(d, fn {_, l} -> t - l >= st.deny_window end), host, t)}}
    end
  end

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
  def code_change(old, st, _extra) when old in [1, {:down, 2}] or is_list(old) do
    cfg = st.cfg |> Map.put(:listener, self()) |> Map.update!(:policy, &Policy.upgrade/1)

    {:ok,
     st
     |> Map.put(:cfg, cfg)
     |> Map.put_new(:grants, %{})
     |> Map.put_new(:denied, %{})
     |> Map.put_new(:deny_window, @deny_window)
     |> migrate()}
  end

  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def terminate(_r, st) do
    :gen_tcp.close(st.ls)
    _ = File.rm(st.sock)
    :ok
  end
end
