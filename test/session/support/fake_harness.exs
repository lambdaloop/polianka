defmodule Polianka.Test.FakeHarness do
  @moduledoc """
  In-test jcode harness API server on a unix socket (wire format of
  jcode-harness-api: `req` tagged requests, `ev` tagged events, `reply_to`).

  Sessions and turns outlive client connections (like jcode with
  continue_on_disconnect), so reconnect and reattach can be tested without a
  real daemon. Messages whose content starts with "hold" stream one delta and
  wait for `release/1` before finishing the turn.
  """
  use GenServer

  def start(path, opts \\ []), do: GenServer.start(__MODULE__, {path, opts})
  def frames(h), do: GenServer.call(h, :frames)
  def release(h), do: GenServer.call(h, :release)
  def drop_clients(h), do: GenServer.call(h, :drop)
  def stop(h), do: GenServer.stop(h)
  @doc "v2 harness only: stop following message_accepted with message_injected (a daemon dying between the two)."
  def no_inject(h, on?), do: GenServer.call(h, {:no_inject, on?})
  @doc "client_msg_ids the harness delivered (injected into a turn), in order."
  def injected(h), do: GenServer.call(h, :injected)
  @doc "Switch the hello answer between v2 (caps granted) and an old daemon (no caps)."
  def v2(h, on?), do: GenServer.call(h, {:v2, on?})
  @doc "Emit a raw jcode event to the session owner."
  def push(h, ev), do: GenServer.call(h, {:push, ev})

  # the daemon ends a turn it stops (a cut, a failure): the session is idle again, so a follow-up is accepted at once
  def settle(h, sid), do: GenServer.call(h, {:settle, sid})
  @doc "Start a turn jcode runs on its own without telling the client (until `release/1`)."
  def busy(h, sid), do: GenServer.call(h, {:busy, sid})

  @doc "Catalog replies: `%{models:, routes:, refreshed: %{models, routes}, after_auth: routes, refuse_efforts: [..], refuse_models: %{spec => msg}, silent: [req]}`."
  def set_tools(h, cfg), do: GenServer.call(h, {:set_tools, cfg})
  @doc "Refuse the next `n` configure_tools requests."
  def fail_tools(h, n), do: GenServer.call(h, {:fail_tools, n})
  def set_catalog(h, cat), do: GenServer.call(h, {:catalog, cat})
  @doc "Frames the harness sent on `attach_session` after a cursor, newest `ring` kept (needs `seq: true`)."
  def seqs(h), do: GenServer.call(h, :seqs)

  @impl true
  def init({path, opts}) do
    File.rm(path)
    {:ok, l} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}, active: false, packet: :line, buffer: 1_048_576])
    me = self()
    spawn_link(fn -> accept(l, me) end)
    caps = Keyword.get(opts, :caps, ["session_tool_reattach", "continue_on_disconnect"])

    {:ok,
     %{
       l: l,
       caps: caps,
       clients: [],
       frames: [],
       sessions: %{},
       n: 0,
       held: nil,
       current: nil,
       save_busy: Keyword.get(opts, :save_busy, 0),
       strict_tools: Keyword.get(opts, :strict_tools, false),
       v2: Keyword.get(opts, :v2, false),
       ids: MapSet.new(),
       no_inject: false,
       seq: Keyword.get(opts, :seq, false),
       ring_size: Keyword.get(opts, :ring, 1000),
       ring: [],
       last_seq: 0
     }}
  end

  defp accept(l, me) do
    case :gen_tcp.accept(l) do
      {:ok, s} ->
        :ok = :gen_tcp.controlling_process(s, me)
        send(me, {:client, s})
        accept(l, me)

      _ ->
        :ok
    end
  end

  @impl true
  def handle_call({:set_tools, cfg}, _f, st),
    do: {:reply, :ok, Map.put(st, :tools, Map.new(Map.get(st, :tools, %{}), fn {k, _} -> {k, cfg} end))}

  def handle_call({:fail_tools, n}, _f, st), do: {:reply, :ok, Map.put(st, :fail_tools, n)}
  def handle_call({:catalog, cat}, _f, st), do: {:reply, :ok, Map.put(st, :catalog, cat)}
  def handle_call(:seqs, _f, st), do: {:reply, Enum.map(Enum.reverse(st.ring), & &1[:seq]), st}
  def handle_call(:injected, _f, st), do: {:reply, Map.get(st, :injected, []), st}
  def handle_call({:v2, on?}, _f, st), do: {:reply, :ok, %{st | v2: on?}}
  def handle_call({:no_inject, on?}, _f, st), do: {:reply, :ok, %{st | no_inject: on?}}
  def handle_call(:frames, _f, st), do: {:reply, Enum.reverse(st.frames), st}
  def handle_call({:push, ev}, _f, st), do: {:reply, :ok, emit(st, ev)}
  def handle_call({:settle, sid}, _f, st), do: {:reply, :ok, put_in(st.sessions[sid].status, "idle")}

  def handle_call({:busy, sid}, _f, st),
    do: {:reply, :ok, %{put_in(st.sessions[sid].status, "running") | held: {sid, "m0"}}}

  def handle_call(:drop, _f, st) do
    Enum.each(st.clients, &:gen_tcp.close/1)
    {:reply, :ok, %{st | clients: [], current: nil}}
  end

  def handle_call(:release, _f, %{held: nil} = st), do: {:reply, :none, st}

  def handle_call(:release, _f, st) do
    {sid, mid} = st.held
    st = %{st | held: nil}
    st = emit(st, %{ev: "text_delta", session_id: sid, text: " world"})
    st = emit(st, %{ev: "text_done", session_id: sid, message_id: mid})
    st = emit(st, %{ev: "turn_done", session_id: sid})
    {:reply, :ok, put_in(st.sessions[sid].status, "idle")}
  end

  @impl true
  def handle_info({:client, s}, st) do
    :inet.setopts(s, active: true)
    {:noreply, %{st | clients: [s | st.clients]}}
  end

  def handle_info({:tcp, s, line}, st) do
    {:ok, f} = JSON.decode(line)
    st = %{st | frames: [f | st.frames], current: s}
    {:noreply, handle(f, s, st)}
  end

  def handle_info({:tcp_closed, s}, st),
    do: {:noreply, %{st | clients: List.delete(st.clients, s), current: if(st.current == s, do: nil, else: st.current)}}

  def handle_info(_, st), do: {:noreply, st}

  defp reply(s, f, body), do: :gen_tcp.send(s, [JSON.encode!(Map.merge(%{v: 1, reply_to: f["id"]}, body)), "\n"])

  defp handle(%{"req" => "hello"} = f, s, st) do
    if st.v2 and is_list(f["caps_wanted"]) do
      reply(s, f, %{
        ev: "hello_ok",
        version: 1,
        server: "fake",
        capabilities: st.caps,
        api_minor: 12,
        granted: f["caps_wanted"]
      })

      :gen_tcp.send(s, [JSON.encode!(%{v: 1, ev: "ready", daemon_epoch: "fake-ep", sessions: [], version: 1}), "\n"])
    else
      reply(s, f, %{ev: "hello_ok", version: 1, server: "fake", capabilities: st.caps})
    end

    st
  end

  defp handle(%{"req" => "ping"} = f, s, st),
    do:
      (
        reply(s, f, %{ev: "pong"})
        st
      )

  defp handle(%{"req" => "create_session"} = f, s, st) do
    sid = "fake-#{st.n + 1}"
    reply(s, f, %{ev: "attached", session: %{session_id: sid, status: "idle"}})
    %{st | n: st.n + 1, sessions: Map.put(st.sessions, sid, %{status: "idle", turn: 0})}
  end

  defp handle(%{"req" => "attach_session", "session_id" => sid} = f, s, st) do
    case st.sessions[sid] do
      nil ->
        reply(s, f, %{ev: "error", code: "unknown_session", message: "no such session"})

      sess ->
        reply(s, f, %{ev: "attached", session: %{session_id: sid, status: sess.status}})
        if st.seq and is_integer(f["resume_after"]), do: replay(st, s, f["resume_after"])
    end

    st
  end

  # jcode refuses while the session runs a turn
  defp handle(%{"req" => "set_session_saved", "session_id" => sid} = f, s, st) do
    busy = Map.get(st, :save_busy, 0)
    st = Map.put(st, :save_busy, busy - 1)

    if busy > 0 or get_in(st.sessions, [sid, :status]) == "running",
      do: reply(s, f, %{ev: "error", code: "busy", message: "Session is busy"}),
      else: reply(s, f, %{ev: "ok"})

    st
  end

  # strict_tools: like jcode, a running session only takes a config identical to the last one
  defp handle(%{"req" => "configure_tools", "session_id" => sid, "tools" => tools} = f, s, st) do
    prev = get_in(st, [:tools, sid])
    fail = Map.get(st, :fail_tools, 0)

    if Map.get(st, :strict_tools) and prev != nil and prev != tools and get_in(st.sessions, [sid, :status]) == "running" do
      reply(s, f, %{ev: "error", code: "internal", message: "Session is busy"})
      st
    else
      if fail > 0 do
        reply(s, f, %{ev: "error", code: "internal", message: "configure failed"})
        Map.put(st, :fail_tools, fail - 1)
      else
        reply(s, f, %{ev: "ok"})
        Map.update(st, :tools, %{sid => tools}, &Map.put(&1, sid, tools))
      end
    end
  end

  defp handle(%{"req" => "configure_tools"} = f, s, st) do
    reply(s, f, %{ev: "ok"})
    st
  end

  # v2 (msg_ids): a repeated client_msg_id is acknowledged as a duplicate and injected at most once
  defp handle(%{"req" => "send_message", "client_msg_id" => c} = f, s, %{v2: true, ids: ids} = st) when is_binary(c) do
    dup = MapSet.member?(ids, c)
    st = %{st | ids: MapSet.put(ids, c)}

    reply(s, f, %{
      ev: "message_accepted",
      session_id: f["session_id"],
      client_msg_id: c,
      disposition: "queued",
      duplicate: dup
    })

    injected = Map.get(st, :injected, [])

    if st.no_inject or c in injected do
      st
    else
      :gen_tcp.send(s, [
        JSON.encode!(%{v: 1, ev: "message_injected", session_id: f["session_id"], client_msg_id: c, turn_id: 1}),
        "\n"
      ])

      accept_message(
        f["session_id"],
        f["content"],
        Map.delete(f, "client_msg_id"),
        s,
        Map.put(st, :injected, injected ++ [c])
      )
    end
  end

  # jcode's translator prefers `client_id` over `client_msg_id` for a steer (translate/requests.rs): the acks carry it
  defp handle(%{"req" => "soft_interrupt", "client_msg_id" => m} = f, s, %{v2: true, ids: ids} = st)
       when is_binary(m) do
    c = f["client_id"] || m
    dup = MapSet.member?(ids, c)
    st = %{st | ids: MapSet.put(ids, c)}

    reply(s, f, %{
      ev: "message_accepted",
      session_id: f["session_id"],
      client_msg_id: c,
      disposition: "queued",
      duplicate: dup
    })

    injected = Map.get(st, :injected, [])

    if st.no_inject or c in injected do
      st
    else
      :gen_tcp.send(s, [
        JSON.encode!(%{v: 1, ev: "message_injected", session_id: f["session_id"], client_msg_id: c, turn_id: 1}),
        "\n"
      ])

      Map.put(st, :injected, injected ++ [c])
    end
  end

  defp handle(%{"req" => "send_message", "session_id" => sid, "content" => text} = f, s, st) do
    if get_in(st.sessions, [sid, :status]) == "running" do
      # jcode's client_processing.rs refuses a message while a turn runs
      reply(s, f, %{ev: "error", message: "Already processing a message"})
      st
    else
      accept_message(sid, text, f, s, st)
    end
  end

  defp handle(%{"req" => r} = f, s, st)
       when r in ~w(list_models get_runtime_info runtime_command notify_auth_changed set_model set_reasoning_effort) do
    cat = Map.get(st, :catalog, %{})
    if r in Map.get(cat, :silent, []), do: st, else: catalog_reply(r, f, s, st, cat)
  end

  defp handle(_f, _s, st), do: st

  defp accept_message(sid, text, f, s, st) do
    sess = st.sessions[sid]
    turn = sess.turn + 1
    mid = "m#{turn}"
    reply(s, f, %{ev: "message_accepted", session_id: sid, message_id: mid})
    st = put_in(st.sessions[sid], %{sess | status: "running", turn: turn})
    st = emit(st, %{ev: "text_delta", session_id: sid, text: "hello"})

    if String.starts_with?(String.replace(text, ~r/^\[Lili · [^\]]*\]\n/, ""), "hold") do
      %{st | held: {sid, mid}}
    else
      st = emit(st, %{ev: "text_done", session_id: sid, message_id: mid})
      st = emit(st, %{ev: "turn_done", session_id: sid})
      put_in(st.sessions[sid].status, "idle")
    end
  end

  defp catalog_reply("list_models", f, s, st, cat),
    do:
      (
        reply(s, f, %{ev: "models", models: Map.get(cat, :models, [])})
        st
      )

  defp catalog_reply("get_runtime_info", f, s, st, cat),
    do:
      (
        reply(s, f, %{ev: "runtime_info", session_id: f["session_id"], routes: Map.get(cat, :routes, [])})
        st
      )

  defp catalog_reply("runtime_command", f, s, st, cat) do
    reply(s, f, %{
      ev: "runtime_command_result",
      session_id: f["session_id"],
      command: f["command"],
      data: nil,
      message: "ok"
    })

    case cat[:refreshed] do
      nil -> st
      new -> Map.put(st, :catalog, cat |> Map.merge(new) |> Map.delete(:refreshed))
    end
  end

  defp catalog_reply("notify_auth_changed", f, s, st, cat) do
    reply(s, f, %{ev: "ok"})

    case cat[:after_auth] do
      nil -> st
      rs -> Map.put(st, :catalog, Map.put(cat, :routes, rs))
    end
  end

  defp catalog_reply("set_model", f, s, st, cat) do
    case Map.get(cat, :refuse_models, %{})[f["model"]] do
      nil -> reply(s, f, %{ev: "ok"})
      msg -> reply(s, f, %{ev: "error", code: "invalid_request", message: msg})
    end

    st
  end

  defp catalog_reply("set_reasoning_effort", f, s, st, cat) do
    if f["effort"] in Map.get(cat, :refuse_efforts, []),
      do:
        reply(s, f, %{
          ev: "error",
          code: "invalid_request",
          message: "invalid_request: effort #{f["effort"]} not supported\ndetail"
        }),
      else: reply(s, f, %{ev: "ok"})

    st
  end

  # event_seq: the ring of the last `ring_size` events; an attach after a cursor older than the ring is told to resync
  defp replay(st, s, after_seq) do
    ring = Enum.reverse(st.ring)
    oldest = ring |> List.first() |> then(&(&1 && &1[:seq]))

    if oldest && after_seq + 1 < oldest do
      :gen_tcp.send(s, [JSON.encode!(%{v: 1, ev: "resync_required", latest_seq: st.last_seq}), "\n"])
    else
      for ev <- ring, ev[:seq] > after_seq, do: :gen_tcp.send(s, [JSON.encode!(Map.put(ev, :v, 1)), "\n"])
    end
  end

  defp emit(%{seq: true} = st, ev) do
    n = st.last_seq + 1
    ev = Map.put(ev, :seq, n)
    st = %{st | last_seq: n, ring: Enum.take([ev | st.ring], st.ring_size)}
    emit(%{st | seq: false}, ev) |> Map.put(:seq, true)
  end

  # events go to the most recent live client (the session owner)
  defp emit(st, ev) do
    case st.clients do
      [s | _] -> :gen_tcp.send(s, [JSON.encode!(Map.put(ev, :v, 1)), "\n"])
      [] -> :ok
    end

    st
  end
end
