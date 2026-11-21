defmodule Polianka.Session.Server do
  @moduledoc """
  One process per agent session. Owns the harness connection to the session's
  private jcode daemon and answers its tool gate. Guard decisions run here,
  never in a shared process; git lookups run in a short-lived task with a
  hard timeout so a hung git blocks only that one call.
  """
  use GenServer
  require Logger
  alias Polianka.{Guard, Metrics}
  alias Polianka.Jcode.Daemon

  @git_timeout_ms 5_000
  @connect_timeout_ms 10_000
  @resend_ms 5_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: via(opts[:id]))
  def via(id), do: {:via, Registry, {Polianka.Registry, {:session, id}}}
  def child_spec(opts), do: %{id: {:session, opts[:id]}, start: {__MODULE__, :start_link, [opts]}, restart: :transient}

  def send_message(id, text), do: GenServer.call(via(id), {:send_message, text}, 15_000)
  def outbox_size(id), do: GenServer.call(via(id), :outbox_size, 5_000)
  def info(id), do: GenServer.call(via(id), :info, 5_000)
  def subscribe(id), do: GenServer.call(via(id), {:subscribe, self()}, 5_000)

  @impl true
  def init(opts) do
    Process.flag(:max_heap_size, %{size: 50_000_000, kill: true, error_logger: true})
    st = %{
      id: opts[:id], home: opts[:home], run: opts[:run], cwd: opts[:cwd], jcode_bin: opts[:jcode_bin],
      policy: opts[:policy] || %{}, sock: nil, buf: "", next_id: 1, waiting: %{}, jsid: nil,
      subs: [], gates: %{}, accept_q: :queue.new(), follow_ups: :queue.new(), inc: incarnation(), seq: 0, outbox: %{}, git: opts[:git] || "git", client: opts[:client] || "polianka-elixir/0.1.0", pending_tools: nil, text: [], status: :connecting, events: 0, turns: 0, started: now()
    }
    Process.send_after(self(), :resend, @resend_ms)
    case Polianka.Budget.restart(st.id) do
      :ok -> {:ok, st, {:continue, :connect}}
      :exhausted ->
        Logger.error("session #{st.id}: #{Polianka.Budget.max()} restarts in #{Polianka.Budget.window_s()} s, errored")
        Metrics.event(st.id, :errored, %{})
        {:ok, %{st | status: :errored}}
    end
  end

  @impl true
  def handle_continue(:connect, st) do
    t0 = now()
    {:ok, how} = Daemon.ensure(st)
    {:ok, sock} = :gen_tcp.connect({:local, Daemon.paths(st.run).api}, 0, [:binary, active: false, packet: :raw, send_timeout: 5_000, send_timeout_close: true], @connect_timeout_ms)
    st = %{st | sock: sock}
    {%{"ev" => "hello_ok"}, st} = sync(st, %{req: "hello", min_version: 1, max_version: 1, client: st.client})
    saved = read_state(st)
    {attached, st} =
      case saved do
        %{"jsid" => jsid} -> sync(st, %{req: "attach_session", session_id: jsid})
        _ -> sync(st, %{req: "create_session", working_dir: st.cwd})
      end
    %{"ev" => "attached", "session" => %{"session_id" => jsid}} = attached
    # follow-ups queued before a node restart are not lost (N1)
    restored = for m <- (saved || %{})["follow_ups"] || [], is_binary(m), do: m
    st = %{st | jsid: jsid, follow_ups: :queue.join(:queue.from_list(restored), st.follow_ups)}
    write_state(st)
    tools = %{gate: true, system_prompt_append: "You run under polianka-elixir (spike)."}
    tools = if st.policy[:enabled], do: Map.put(tools, :enabled, st.policy[:enabled]), else: tools
    # Reattached mid-turn: jcode refuses to reconfigure a busy session's tools
    # (sdk.rs owner check); retry when the turn ends. §5.3.1 removes this.
    {st, busy} =
      case sync(st, %{req: "configure_tools", session_id: jsid, tools: tools}) do
        {%{"ev" => "ok"}, st} -> {st, false}
        {%{"ev" => "error", "message" => "Session is busy"}, st} -> {%{st | pending_tools: tools}, true}
      end
    :inet.setopts(sock, active: :once)
    Metrics.event(st.id, :connected, %{ms: now() - t0, daemon: how, reattached: saved != nil})
    Logger.info("session #{st.id} attached #{jsid} (#{how}) in #{now() - t0} ms")
    # The daemon died with a turn in flight: report that turn failed, once.
    if saved && saved["working"] && how == :launched do
      Metrics.event(st.id, :turn_failed, %{reason: :daemon_restarted})
      fanout(st, %{"ev" => "turn_failed", "reason" => "daemon restarted"})
    end
    st = %{st | status: if(busy, do: :working, else: :idle)}
    unless busy, do: write_state(st)
    {:noreply, st}
  end

  @impl true
  # A turn is running: queue the message as a follow-up and send it when
  # the turn ends (the bridge has one pending-message slot; never abort).
  def handle_call({:send_message, text}, _from, %{status: :working} = st) do
    st = %{st | follow_ups: :queue.in(text, st.follow_ups)}
    write_state(st)
    {:reply, :ok, st}
  end

  def handle_call({:send_message, text}, from, st) do
    {_id, st} = req(st, %{req: "send_message", session_id: st.jsid, content: text})
    st = %{st | status: :working, accept_q: :queue.in(from, st.accept_q)}
    write_state(st)
    {:noreply, st}
  end

  def handle_call(:outbox_size, _from, st), do: {:reply, map_size(st.outbox), st}
  def handle_call(:info, _from, st),
    do: {:reply, Map.take(st, [:id, :jsid, :status, :events, :turns, :run, :home]) |> Map.put(:guard, Guard.version()), st}

  def handle_call({:subscribe, pid}, _from, st), do: {:reply, :ok, %{st | subs: [pid | st.subs]}}

  @impl true
  def handle_info({:tcp, s, data}, %{sock: s} = st) do
    {lines, rest} = split(st.buf <> data)
    st = Enum.reduce(lines, %{st | buf: rest}, &frame/2)
    :inet.setopts(s, active: :once)
    {:noreply, st}
  end

  def handle_info({:tcp_closed, s}, %{sock: s} = st) do
    Logger.warning("session #{st.id}: harness connection closed")
    Metrics.event(st.id, :conn_closed, %{})
    {:stop, :conn_closed, st}
  end

  def handle_info({:gate_done, call_id, t0, decision}, st) do
    {:noreply, gate_reply(st, call_id, t0, decision, :tracked)}
  end

  # Exact acks for this incarnation only: a seq lost in a store crash stays
  # in the outbox and is resent.
  def handle_info({:stored, _sid, inc, seqs}, %{inc: inc} = st),
    do: {:noreply, %{st | outbox: Map.drop(st.outbox, seqs)}}

  def handle_info({:stored, _sid, _old_inc, _seqs}, st), do: {:noreply, st}

  # Unacked events older than one period are cast again (inserts are idempotent).
  def handle_info(:resend, st) do
    Process.send_after(self(), :resend, @resend_ms)
    if map_size(st.outbox) > 0 and Process.whereis(Polianka.Store),
      do: for({seq, body} <- st.outbox, do: Polianka.Store.append(st.id, st.inc, seq, body))
    {:noreply, st}
  end

  def handle_info(_m, st), do: {:noreply, st}

  # --- frames --------------------------------------------------------------

  defp frame(line, st) do
    case JSON.decode(line) do
      {:ok, ev} -> event(ev, %{st | events: st.events + 1})
      _ -> st
    end
  end

  defp event(%{"ev" => "tool_call", "name" => "jcode_tool_gate", "call_id" => cid, "input" => inp}, st) do
    t0 = System.monotonic_time(:microsecond)
    case Guard.decide(st.policy, inp["tool"], inp["input"] || %{}, inp["cwd"] || st.cwd) do
      {:check_tracked, path} ->
        me = self()
        policy = st.policy
        Task.start(fn ->
          tracked = git_tracked(st.git, path)
          send(me, {:gate_done, cid, t0, Guard.decide_tracked(policy, path, tracked)})
        end)
        st
      d -> gate_reply(st, cid, t0, d, :plain)
    end
  end

  defp event(%{"ev" => "tool_call", "call_id" => cid, "name" => name}, st) do
    send_frame(st, %{req: "tool_result", session_id: st.jsid, call_id: cid, output: "", error: "unknown custom tool #{name}"})
    st
  end

  defp event(%{"ev" => "message_accepted"} = ev, st) do
    st = case :queue.out(st.accept_q) do
      {{:value, from}, q} -> GenServer.reply(from, :ok); %{st | accept_q: q}
      {:empty, _} -> st
    end
    fanout(st, ev)
  end

  defp event(%{"ev" => "turn_done"} = ev, st) do
    st = fanout(%{st | status: :idle, turns: st.turns + 1}, ev)
    st = case st.pending_tools do
      nil -> st
      tools ->
        {_id, st} = req(%{st | pending_tools: nil}, %{req: "configure_tools", session_id: st.jsid, tools: tools})
        Metrics.event(st.id, :tools_reconfigured, %{})
        st
    end
    case :queue.out(st.follow_ups) do
      {{:value, text}, q} ->
        # persisted as sent before it is sent: at most once across a node kill
        st = %{st | follow_ups: q, status: :working}
        write_state(st)
        {_id, st} = req(st, %{req: "send_message", session_id: st.jsid, content: text})
        st
      {:empty, _} -> write_state(st); st
    end
  end
  defp event(%{"ev" => "session_status", "status" => "running"} = e, st), do: fanout(%{st | status: :working}, e)
  defp event(%{"ev" => "text_delta"} = e, st),
    do: fanout(%{st | status: :working, text: [st.text | [e["text"] || ""]]}, e)
  defp event(%{"ev" => "wake_requested"} = e, st) do
    Metrics.event(st.id, :wake_requested, %{reason: e["reason"]})
    st = fanout(st, e)
    text = e["notification"] || ""
    if st.status == :working do
      st = %{st | follow_ups: :queue.in(text, st.follow_ups)}
      write_state(st)
      st
    else
      {_id, st} = req(st, %{req: "send_message", session_id: st.jsid, content: text})
      %{st | status: :working}
    end
  end
  defp event(%{"ev" => "tool_start"} = e, st), do: fanout(%{st | status: :working}, e)
  # The full message text is durable with text_done (deltas are not stored).
  defp event(%{"ev" => "text_done"} = e, st),
    do: fanout(%{st | text: []}, Map.put_new(e, "text", IO.iodata_to_binary(st.text)))
  defp event(%{"reply_to" => id} = ev, st) when is_map_key(st.waiting, id) do
    {from, waiting} = Map.pop(st.waiting, id)
    GenServer.reply(from, ev)
    %{st | waiting: waiting}
  end
  defp event(ev, st), do: fanout(st, ev)

  defp fanout(st, ev) do
    st = store(st, ev)
    for p <- st.subs, do: send(p, {:session_event, st.id, ev})
    Metrics.stream(st.id, ev)
    if ev["ev"] in ["text_delta", "turn_done", "tool_done"] and Process.whereis(Polianka.Edge.Link),
      do: Polianka.Edge.Link.publish(st.id, Map.take(ev, ["ev", "text", "name", "error"]))
    st
  end

  # Durable events go to the store by cast; the session keeps them in an
  # outbox until acked and never waits on the store (§6.3, §13a).
  @durable ~w(text_done tool_done turn_done turn_failed message_accepted)
  defp store(st, %{"ev" => ev} = e) when ev in @durable do
    # Always numbered and kept: if the store is down the :resend timer
    # delivers it later.
    seq = st.seq + 1
    body = JSON.encode!(e)
    if Process.whereis(Polianka.Store), do: Polianka.Store.append(st.id, st.inc, seq, body)
    %{st | seq: seq, outbox: Map.put(st.outbox, seq, body)}
  end
  defp store(st, _), do: st

  # Unique per process start, sortable: a restarted session never reuses keys.
  defp incarnation,
    do: "#{System.os_time(:microsecond)}-#{:erlang.unique_integer([:positive, :monotonic])}"

  defp gate_reply(st, cid, t0, decision, kind) do
    out = case decision do
      :allow -> %{allow: true}
      {:block, why} -> %{allow: false, reason: why}
    end
    send_frame(st, %{req: "tool_result", session_id: st.jsid, call_id: cid, output: JSON.encode!(out)})
    us = System.monotonic_time(:microsecond) - t0
    Metrics.gate(st.id, kind, us)
    {dec, why} = case decision do :allow -> {"allow", nil}; {:block, r} -> {"block", r} end
    Metrics.event(st.id, :gate_decision, %{decision: dec, reason: why, kind: kind, us: us})
    st
  end

  # git ls-files under coreutils timeout: the OS kills a hung git.
  defp git_tracked(git, path) do
    secs = div(@git_timeout_ms, 1000)
    case System.cmd("timeout", ["-s", "KILL", "#{secs}", git, "-C", Path.dirname(path), "ls-files", "--error-unmatch", "--", Path.basename(path)], stderr_to_stdout: true) do
      {_, 0} -> true
      {_, 137} -> :timeout
      {_, 124} -> :timeout
      _ -> false
    end
  end

  # --- wire ----------------------------------------------------------------

  defp req(st, body) do
    id = st.next_id
    send_frame(st, Map.merge(%{v: 1, id: id}, body))
    {id, %{st | next_id: id + 1}}
  end

  defp send_frame(st, body), do: :ok = :gen_tcp.send(st.sock, [JSON.encode!(Map.put_new(body, :v, 1)), "\n"])

  # Synchronous request during connect only (socket passive).
  defp sync(st, body) do
    {id, st} = req(st, body)
    recv_until(st, id, now() + @connect_timeout_ms)
  end

  defp recv_until(st, id, deadline) do
    {lines, rest} = split(st.buf)
    case Enum.find_index(lines, fn l -> match?({:ok, %{"reply_to" => ^id}}, JSON.decode(l)) end) do
      nil ->
        {:ok, data} = :gen_tcp.recv(st.sock, 0, max(deadline - now(), 1))
        recv_until(%{st | buf: st.buf <> data}, id, deadline)
      i ->
        {:ok, ev} = JSON.decode(Enum.at(lines, i))
        keep = Enum.drop(lines, i + 1)
        {ev, %{st | buf: Enum.map_join(keep, "", &(&1 <> "\n")) <> rest}}
    end
  end

  defp split(buf) do
    parts = String.split(buf, "\n")
    {Enum.drop(parts, -1) |> Enum.reject(&(&1 == "")), List.last(parts)}
  end

  defp state_file(st), do: Path.join(st.home, "polianka-session.json")
  defp read_state(st), do: with({:ok, b} <- File.read(state_file(st)), {:ok, m} <- JSON.decode(b), do: m, else: (_ -> nil))
  # temp file + rename: a crash mid-write never leaves a torn state file (N2)
  defp write_state(st) do
    f = state_file(st)
    tmp = f <> ".tmp"
    File.write!(tmp, JSON.encode!(%{jsid: st.jsid, working: st.status == :working, follow_ups: :queue.to_list(st.follow_ups)}))
    File.rename!(tmp, f)
  end
  defp now, do: System.monotonic_time(:millisecond)
end
