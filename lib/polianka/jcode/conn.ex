defmodule Polianka.Jcode.Conn do
  @moduledoc """
  Harness JSONL connection to one session's private jcode daemon (spec §5.1).

  Split in two halves:

    * `handshake/2` runs in the session's connect task (passive socket, hard
      deadline): hello with version negotiation, attach or create, configure_tools
      with the owner token. It never runs in a long-lived process, so a slow
      daemon only delays that one session's connect.
    * the `Conn` process (sibling of `Session.Server` under `Session.Supervisor`,
      one_for_all) owns the socket afterwards: framing, line length cap, request
      ids, replies and the event stream, all forwarded to the owner as
      `{:jcode, conn_pid, %JcodeFrame{}}` / `{:jcode_reply, ref, frame}`. Sends go through
      `:gen_tcp` with `send_timeout` (S10): a stuck daemon closes the socket,
      the Conn exits and the session supervisor reconnects.

  Owner reattach (jcode §5.3.1): when hello_ok lists `session_tool_reattach`
  and `continue_on_disconnect`, the hello sets `continue_on_disconnect: true`
  and configure_tools carries `owner_token` + `owner_grace_ms`, so a node
  restart keeps the turn, the gate and pending tool calls (they are re-sent on
  reconfigure). Older daemons: hello as a mobile client name (jcode keeps
  mobile turns alive, spike finding 1) and reconfigure after the turn when the
  session is busy (finding 2).
  """
  use GenServer
  @vsn 3
  require Logger
  alias Polianka.Boundary.{JcodeFrame, Parse}
  alias Polianka.Harness.Jcode.Hello

  # Harness API major versions this module speaks: current and previous (§5.1).
  # jcode's API_VERSION_MAJOR is 1 today and v0 never existed, so the previous
  # slot is empty until jcode ships v2; bump @current then and v1 stays accepted.
  @current 1
  @versions Enum.filter([@current, @current - 1], &(&1 >= 1))
  @min_version Enum.min(@versions)
  @max_version Enum.max(@versions)
  @max_line Application.compile_env(:polianka, :jcode_max_line, 256 * 1024 * 1024)
  @send_timeout_ms 5_000
  @client "polianka-elixir/0.2.0"

  def versions, do: @versions
  def max_line, do: @max_line
  @doc "How long the daemon holds the tools after a disconnect (jcode caps it at 600 s)."
  def grace_ms, do: Polianka.Config.get(:jcode_owner_grace_ms)

  @doc "Capabilities that turn on the owner-token path (both required)."
  def reattach_caps, do: ["session_tool_reattach", "continue_on_disconnect"]

  # ------------------------------------------------------------ handshake

  @doc """
  Connect and handshake. `opts`: `:socket` (path), `:deadline` (monotonic ms),
  `:jsid` (resume) or `:cwd` (create), `:tools` (ToolConfiguration map without
  owner fields), `:owner_token`, `:client` (override). Returns
  `{:ok, sock, info}` where info has `:jsid, :caps, :version, :server,
  :reattach, :tools_pending, :buffer, :recovery, :attached_status` or
  `{:error, reason}`. The socket is passive; hand it to `start_link/1`.
  """
  def handshake(opts) do
    deadline = opts[:deadline] || now() + 10_000

    with {:ok, sock} <- connect(opts[:socket], deadline) do
      case do_handshake(sock, opts, deadline) do
        {:ok, info} ->
          {:ok, info.sock, Map.delete(info, :sock)}

        err ->
          :gen_tcp.close(sock)
          err
      end
    end
  end

  defp connect(path, deadline) do
    :gen_tcp.connect(
      {:local, path},
      0,
      [:binary, active: false, packet: :raw, send_timeout: @send_timeout_ms, send_timeout_close: true],
      left(deadline)
    )
  end

  defp do_handshake(sock, opts, deadline) do
    w = %{sock: sock, buf: "", id: 0, deadline: deadline, extra: []}
    # One hello with our own name: it asks for the v2 caps and an explicit lifetime. A daemon that
    # ignores caps_wanted is on the legacy branch (no msg_ids): owner token only with both old caps.
    hello1 = Map.merge(hello(opts[:client] || @client, true), Hello.fields(grace_ms()))

    with {:ok, %{"ev" => "hello_ok"} = ok, w} <- sync(w, hello1) do
      {reattach, _lifetime} = Hello.reattach(ok, reattach_caps())
      finish(w, ok, ok["capabilities"] || [], reattach, opts)
    else
      {:ok, %{"ev" => "error"} = ev, _} -> {:error, {:hello, ev["code"], ev["message"]}}
      {:ok, ev, _} -> {:error, {:hello, ev}}
      err -> err
    end
  end

  @doc false
  def hello_frame(client, cod), do: hello(client, cod)

  defp hello(client, cod) do
    base = %{req: "hello", min_version: @min_version, max_version: @max_version, client: client}
    if cod, do: Map.put(base, :continue_on_disconnect, true), else: base
  end

  @doc "True when a hello_ok `version` is one this module speaks."
  def version_ok?(v), do: v in @versions

  defp finish(w, ok, caps, reattach, opts) do
    with true <- version_ok?(ok["version"] || @current) || {:error, {:unsupported_version, ok["version"], @versions}},
         {:ok, w} <- live(w, ok) do
      do_finish(w, ok, caps, reattach, opts)
    end
  end

  # H6: on a daemon that granted `ready`, one `ping` answered within the handshake deadline is the liveness
  # check (the `ready{daemon_epoch}` frame itself reaches the session as an early event)
  defp live(w, ok) do
    if "ready" in Hello.granted(ok) do
      case sync(w, %{req: "ping"}) do
        {:ok, %{"ev" => "pong"}, w} -> {:ok, w}
        {:ok, ev, _} -> {:error, {:ping, ev["ev"]}}
        err -> err
      end
    else
      {:ok, w}
    end
  end

  defp do_finish(w, ok, caps, reattach, opts) do
    attach = if opts[:jsid], do: Hello.attach(opts[:jsid], opts[:resume_after], Hello.granted(ok)), else: create(opts)

    case sync(w, attach) do
      {:ok, %{"ev" => "attached", "session" => %{"session_id" => jsid} = sess}, w} ->
        configure(w, ok, caps, reattach, jsid, sess, opts)

      {:ok, %{"ev" => "error", "code" => "unknown_session"}, _} ->
        {:error, :unknown_session}

      {:ok, %{"ev" => "error"} = ev, _} ->
        {:error, {:attach, ev["code"], ev["message"]}}

      {:ok, ev, _} ->
        {:error, {:attach, ev}}

      err ->
        err
    end
  end

  defp configure(w, ok, caps, reattach, jsid, sess, opts) do
    tools = tool_config(opts[:tools] || %{}, reattach, opts[:owner_token])
    tools = Hello.with_timeouts(tools, Hello.granted(ok), caps)

    case sync(w, %{req: "configure_tools", session_id: jsid, tools: tools}) do
      {:ok, %{"ev" => "ok"}, w} ->
        {:ok, info(w, ok, caps, reattach, jsid, sess, nil) |> Map.put(:sent_tools, tools)}

      # Busy turn with a changed tool config (e.g. a new release): jcode only rebinds
      # a token owner whose config is identical, so take the overlay back with the
      # config sent last time and apply the new one after turn_done.
      {:ok, %{"ev" => "error", "message" => "Session is busy"}, w} ->
        busy_reattach(w, ok, caps, reattach, jsid, sess, tools, opts)

      {:ok, %{"ev" => "error"} = ev, _} ->
        {:error, {:configure_tools, ev["message"]}}

      {:ok, ev, _} ->
        {:error, {:configure_tools, ev}}

      err ->
        err
    end
  end

  defp busy_reattach(w, ok, caps, reattach, jsid, sess, tools, opts) do
    prev = prev_tools(opts[:prev_tools], reattach, opts[:owner_token])
    mk = fn w -> info(w, ok, caps, reattach, jsid, sess, tools) end

    case if(reattach, do: rebind_configs(prev, tools), else: []) do
      # older daemon reattached mid-turn: reconfigure after turn_done (finding 2)
      [] ->
        {:ok, if(reattach, do: Map.put(mk.(w), :rebind_failed, "no other tool config to rebind with"), else: mk.(w))}

      cfgs ->
        rebind(w, jsid, mk, cfgs)
    end
  end

  # Configs a held overlay can match, in order: the one sent last time, then the same with no
  # prompt append. Past the owner grace jcode fails the overlay closed (drops the prompt append,
  # keeps tools, gate and token), so neither the new nor the previous config is identical any more.
  @doc false
  def rebind_configs(prev, tools) do
    closed = &Map.delete(&1, "system_prompt_append")
    Enum.uniq(Enum.reject([prev, prev && closed.(prev), closed.(tools)], &(&1 == nil or &1 == tools)))
  end

  defp rebind(w, jsid, mk, [cfg | rest]) do
    case sync(w, %{req: "configure_tools", session_id: jsid, tools: cfg}) do
      {:ok, %{"ev" => "ok"}, w} ->
        {:ok, mk.(w) |> Map.put(:sent_tools, cfg) |> Map.put(:rebound_prev, true)}

      {:ok, _, w} when rest != [] ->
        rebind(w, jsid, mk, rest)

      # not bound: the server logs it and applies the new config after turn_done
      {:ok, ev, w} ->
        Logger.warning("jcode conn: busy reattach rebind of #{jsid} refused: #{inspect(ev["message"] || ev)}")
        {:ok, mk.(w) |> Map.put(:rebind_failed, "previous config refused: #{ev["message"] || ev["ev"]}")}

      err ->
        err
    end
  end

  # The config sent last time (identical JSON is what jcode compares). Sent as is even when its
  # owner token is not the current one (a new home made a new token): the daemon still holds it.
  defp prev_tools(%{} = prev, true, token) when is_binary(token) do
    if is_binary(prev["owner_token"]), do: prev, else: nil
  end

  defp prev_tools(_, _, _), do: nil

  defp create(opts) do
    m = %{req: "create_session"}
    m = if opts[:cwd], do: Map.put(m, :working_dir, opts[:cwd]), else: m
    if opts[:system_prompt], do: Map.put(m, :system_prompt, opts[:system_prompt]), else: m
  end

  @doc "The ToolConfiguration frame: owner fields only when the daemon supports them."
  def tool_config(tools, reattach, token) do
    tools = Map.new(tools, fn {k, v} -> {to_string(k), v} end) |> Map.drop(["owner_token", "owner_grace_ms"])

    if reattach and is_binary(token),
      do: Map.merge(tools, %{"owner_token" => token, "owner_grace_ms" => grace_ms()}),
      else: tools
  end

  defp info(w, ok, caps, reattach, jsid, sess, pending) do
    %{
      jsid: jsid,
      caps: caps,
      granted: Hello.granted(ok),
      branch: Hello.branch(Hello.granted(ok)),
      version: ok["version"],
      server: ok["server"],
      reattach: reattach,
      tools_pending: pending,
      buffer: w.buf,
      early: Enum.reverse(w.extra),
      next_id: w.id + 1,
      attached_status: sess["status"],
      sock: w.sock
    }
  end

  # Synchronous request on the passive socket. Frames that are not the reply
  # (streaming events, session_recovery before attached) are kept in order.
  defp sync(w, body) do
    id = w.id + 1
    w = %{w | id: id}

    case :gen_tcp.send(w.sock, encode(Map.merge(%{v: 1, id: id}, body))) do
      :ok -> recv_reply(w, id)
      {:error, e} -> {:error, {:send, e}}
    end
  end

  defp recv_reply(w, id) do
    case take_line(w.buf) do
      {:line, line, rest} ->
        case JSON.decode(line) do
          {:ok, %{"reply_to" => ^id} = ev} -> {:ok, ev, %{w | buf: rest}}
          {:ok, ev} -> recv_reply(%{w | buf: rest, extra: [ev | w.extra]}, id)
          _ -> recv_reply(%{w | buf: rest}, id)
        end

      :more when byte_size(w.buf) > @max_line ->
        oversized_line(w, id)

      :more ->
        case :gen_tcp.recv(w.sock, 0, left(w.deadline)) do
          {:ok, data} -> recv_reply(append_unless_skipping(w, data), id)
          {:error, :timeout} -> {:error, :handshake_timeout}
          {:error, e} -> {:error, {:recv, e}}
        end
    end
  end

  # an oversized event streamed before the reply (replayed history) is dropped like the post-handshake path does:
  # failing made the session reconnect, get the same frame again and fail again; only the reply itself is fatal
  defp oversized_line(w, id) do
    head = binary_part(w.buf, 0, min(byte_size(w.buf), 512))

    if String.contains?(head, ~s("reply_to":#{id})) do
      {:error, :line_too_long}
    else
      Logger.error("jcode conn: handshake frame over #{@max_line} bytes dropped (#{inspect(head)})")
      recv_reply(w |> Map.put(:skipping, true) |> Map.put(:buf, ""), id)
    end
  end

  defp append_unless_skipping(%{skipping: true} = w, data) do
    case :binary.split(data, "\n") do
      [_] -> w
      [_, rest] -> w |> Map.put(:skipping, false) |> Map.put(:buf, w.buf <> rest)
    end
  end

  defp append_unless_skipping(w, data), do: %{w | buf: w.buf <> data}

  # ------------------------------------------------------------ process

  @doc """
  Start the socket owner. `opts`: `:owner` (pid), `:sock` and `:info` from
  `handshake/1` (then `controlling_process` must hand the socket over), or
  nothing: an idle Conn that waits for `adopt/3`.
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

  def child_spec(opts),
    do: %{id: :conn, start: {__MODULE__, :start_link, [opts]}, restart: :permanent}

  @doc "Give a connected socket (already handed over with controlling_process) to this Conn."
  def adopt(conn, sock, info, owner), do: GenServer.call(conn, {:adopt, sock, info, owner}, 5_000)

  @doc "Send a request. Returns its id; the reply arrives as `{:jcode, conn, frame}` with reply_to = id."
  def request(conn, body, timeout \\ 5_000), do: GenServer.call(conn, {:req, body}, timeout)

  @doc "Fire-and-forget frame (tool_result). Errors close the socket and stop the Conn."
  def cast(conn, body), do: GenServer.cast(conn, {:send, body})

  def close(conn), do: GenServer.cast(conn, :close)

  @doc """
  Close the socket but keep this Conn running (no restart of the pair), so
  the owner can `adopt/4` a new socket, e.g. after a binary swap.
  """
  def detach(conn), do: GenServer.call(conn, :detach, 5_000)

  @doc """
  Stop reading the socket (step 21, backpressure): the frame being read is delivered, then no more until
  `resume/1`. The daemon's own ring buffers the events meanwhile (a `resume_after` replay or `resync_required`).
  """
  def pause(conn), do: GenServer.cast(conn, :pause)

  @doc "Read the socket again after `pause/1`."
  def resume(conn), do: GenServer.cast(conn, :resume)

  defmodule State do
    @moduledoc false
    @enforce_keys [:owner]
    defstruct [:sock, :owner, :skip, vsn: 3, buf: "", next_id: 1, frames: 0, paused: false]
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, false)
    if opts[:session_id], do: Polianka.Session.Budget.started(opts[:session_id], self(), :conn)
    {:ok, %State{owner: opts[:owner]}}
  end

  @impl true
  def handle_call({:adopt, sock, info, owner}, _from, st) do
    st = %{
      st
      | sock: sock,
        owner: owner,
        buf: info[:buffer] || "",
        next_id: info[:next_id] || 1,
        paused: false,
        skip: nil
    }

    Process.monitor(owner)
    # events read during the handshake go out first, in order
    for ev <- info[:early] || [], do: forward(%{owner: owner}, ev)
    st = drain(st)
    :ok = :inet.setopts(sock, active: :once)
    {:reply, :ok, st}
  end

  def handle_call(:detach, _from, st) do
    if st.sock, do: :gen_tcp.close(st.sock)
    {:reply, :ok, %{st | sock: nil, buf: "", skip: nil}}
  end

  def handle_call({:req, _}, _from, %{sock: nil} = st), do: {:reply, {:error, :not_connected}, st}

  def handle_call({:req, body}, _from, st) do
    id = st.next_id

    case :gen_tcp.send(st.sock, encode(Map.merge(%{v: 1, id: id}, stringify(body)))) do
      :ok -> {:reply, {:ok, id}, %{st | next_id: id + 1}}
      {:error, e} -> {:stop, {:send_failed, e}, {:error, e}, st}
    end
  end

  @impl true
  def handle_cast({:send, _}, %{sock: nil} = st), do: {:noreply, st}

  def handle_cast({:send, body}, st) do
    case :gen_tcp.send(st.sock, encode(Map.merge(%{v: 1}, stringify(body)))) do
      :ok -> {:noreply, st}
      {:error, e} -> {:stop, {:send_failed, e}, st}
    end
  end

  def handle_cast(:pause, st), do: {:noreply, %{st | paused: true}}

  def handle_cast(:resume, st) do
    if st.sock, do: :inet.setopts(st.sock, active: :once)
    {:noreply, %{st | paused: false}}
  end

  def handle_cast(:close, st) do
    if st.sock, do: :gen_tcp.close(st.sock)
    {:stop, :normal, %{st | sock: nil}}
  end

  @impl true
  def handle_info({:tcp, s, data}, %{sock: s} = st) do
    st = st |> skip_or_append(data) |> drain()

    st =
      if byte_size(st.buf) > @max_line do
        # one oversized frame (a history full of images): drop that frame, keep the
        # connection; closing made the session reconnect, ask again and crash-loop
        head = binary_part(st.buf, 0, min(byte_size(st.buf), 512))
        Logger.error("jcode conn: frame over #{@max_line} bytes dropped (#{inspect(head)})")
        %{st | buf: "", skip: %{head: head, bytes: byte_size(st.buf)}}
      else
        st
      end

    if not st.paused, do: :inet.setopts(s, active: :once)
    {:noreply, st}
  end

  # Abnormal on purpose: Session.Supervisor (one_for_all) restarts the pair and
  # reconnects; jcode keeps the turn. Counts toward the session's budget.
  def handle_info({:tcp_closed, s}, %{sock: s} = st), do: {:stop, :conn_closed, st}
  def handle_info({:tcp_error, s, why}, %{sock: s} = st), do: {:stop, {:tcp_error, why}, st}
  def handle_info({:DOWN, _, :process, pid, _}, %{owner: pid} = st), do: {:stop, :normal, st}
  def handle_info(_, st), do: {:noreply, st}

  @impl true
  # v1 had no vsn field, v2 was a plain map: paused and skip came and went as ad-hoc keys
  def code_change(_old, %State{} = st, _extra), do: {:ok, %{st | vsn: @vsn}}
  def code_change(_old, %{} = st, _extra), do: {:ok, struct(State, Map.put(st, :vsn, @vsn))}

  defp skip_or_append(st, data) do
    case st.skip do
      nil ->
        %{st | buf: st.buf <> data}

      sk ->
        case :binary.split(data, "\n") do
          [_] ->
            %{st | skip: %{sk | bytes: sk.bytes + byte_size(data)}}

          [tail, rest] ->
            forward(st, dropped_event(sk.head, sk.bytes + byte_size(tail)))
            %{st | buf: rest, skip: nil}
        end
    end
  end

  @doc false
  # what the dropped frame was, from its first bytes, so a waiter can give up
  def dropped_event(head, bytes) do
    pick = fn re ->
      case Regex.run(re, head) do
        [_, v] -> v
        _ -> nil
      end
    end

    rt = pick.(~r/"reply_to":(\d+)/)

    %{
      "ev" => "frame_dropped",
      "bytes" => bytes,
      "orig_ev" => pick.(~r/"ev":"([a-z_]+)"/),
      "reply_to" => rt && String.to_integer(rt),
      "call_id" => pick.(~r/"call_id":"([^"\\]+)"/)
    }
  end

  # the owner gets a `%JcodeFrame{}`; a frame the parser refuses is counted and dropped
  defp forward(st, ev) do
    case Parse.check(:jcode_frame, ev, &JcodeFrame.parse/1) do
      {:ok, frame} -> send(st.owner, {:jcode, self(), frame})
      {:error, _} -> Logger.warning("jcode conn: frame without an ev dropped")
    end
  end

  defp drain(st) do
    case take_line(st.buf) do
      {:line, line, rest} ->
        case JSON.decode(line) do
          {:ok, ev} when is_map(ev) ->
            forward(st, ev)

          _ ->
            Logger.warning("jcode conn: undecodable frame (#{byte_size(line)} bytes)")
        end

        drain(%{st | buf: rest, frames: st.frames + 1})

      :more ->
        st
    end
  end

  # ------------------------------------------------------------ framing

  @doc false
  def take_line(buf) do
    case :binary.split(buf, "\n") do
      [line, rest] -> if line == "", do: take_line(rest), else: {:line, line, rest}
      [_] -> :more
    end
  end

  @doc false
  def encode(body), do: [JSON.encode!(body), "\n"]

  defp stringify(m) when is_map(m), do: m

  defp left(deadline), do: max(deadline - now(), 1)
  defp now, do: System.monotonic_time(:millisecond)
end
