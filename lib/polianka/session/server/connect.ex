defmodule Polianka.Session.Server.Connect do
  @moduledoc "Connecting a session: daemon launch, handshake task and the connected transition."

  require Logger
  import Polianka.Session.Server.Base
  alias Polianka.Edge.Runtime.HostDeps
  alias Polianka.Harness.H
  alias Polianka.Harness.Jcode.Acks
  alias Polianka.Metrics
  alias Polianka.Session.Server
  alias Polianka.Session.Server.{DaemonGuard, Delivery, Fanout, History, Msg, Persist, Resume, Retry, ToolSetup, Turns}
  alias Polianka.Topic.Owner

  def connect_args(d) do
    %{
      id: d.id,
      home: d.home,
      run: d.run,
      cwd: d.cwd,
      jcode_bin: H.binary(d.jcode_bin),
      jsid: d.jsid,
      client: d.client,
      policy: d.policy,
      role: d.role,
      deadline: now() + d.connect_ms - 500,
      connect_ms: d.connect_ms,
      owner_token: Server.owner_token(d.home),
      sandbox: d.sandbox,
      resume_after: Map.get(d, :jcode_seq),
      # E1: in-flight inputs the old daemon already injected, read off the session process (delivered_cmds/1)
      topic: d.topic || d.id,
      inflight_cmds: for(%{"cmd_id" => c} when is_binary(c) <- Map.get(d, :inflight, []), do: c),
      ping: Acks.v2?(d),
      # a child owns its run dir: a live daemon with a stale sandbox spec is relaunched (H.stale_sandbox/1)
      respec: to_string(d.role) not in ["manager", "root"]
    }
  end

  @doc """
  The daemon's sandbox input (`Polianka.Sandbox.Session.input/1`): `opts[:sandbox]`
  as given when a map, none when `false`; otherwise built from `opts[:access]`
  (and `:repo`, `:git_repos`) when `config :polianka, :sandbox` is on.
  """
  def sandbox_input(opts) do
    case opts[:sandbox] do
      %{} = m ->
        m

      false ->
        nil

      v when v == true or v == nil ->
        if v == true or Polianka.Sandbox.Session.enabled?() do
          Polianka.Sandbox.Session.input(
            id: opts[:id],
            access: opts[:access],
            repo: opts[:repo],
            cwd: opts[:cwd],
            home: opts[:home],
            run: opts[:run],
            git_repos: opts[:git_repos]
          )
        end
    end
  end

  @doc false
  def connect(a, conn, owner) do
    case if(Retry.sandbox_refused?(a[:role], a[:sandbox]), do: :sandbox_required, else: ensure(a)) do
      {:ok, how} ->
        # the daemon is up: the handshake gets its own full window, not what the launch left over
        if is_pid(owner), do: send(owner, {:connect_step, :daemon})
        deadline = if a[:connect_ms], do: max(a.deadline, now() + a.connect_ms - 500), else: a.deadline

        opts = [
          socket: H.api_socket(a.run),
          deadline: deadline,
          jsid: a.jsid,
          cwd: a.cwd,
          tools: ToolSetup.tools(a.policy, a[:role], a[:sandbox] != nil),
          owner_token: a.owner_token,
          client: a.client,
          prev_tools: ToolSetup.read_tools(a.home, a.id),
          resume_after: a[:resume_after]
        ]

        with {:ok, sock, info} <- H.handshake(opts),
             :ok <- ToolSetup.tool_gate_ok(sock, info, a[:sandbox] != nil) do
          pid = GenServer.whereis(conn)
          :ok = :gen_tcp.controlling_process(sock, pid)
          _ = owner
          delivered = if how == :launched, do: delivered_cmds(a), else: MapSet.new()
          {:ok, sock, info, how, delivered}
        end

      err ->
        {:error, {:daemon, err}}
    end
  catch
    kind, why -> {:error, {:daemon, {kind, why}}}
  end

  # every daemon launch, relaunches too, goes through this node's start guard when one runs (SingleDaemon)
  defp ensure(a), do: DaemonGuard.ensure(a[:id], ensure_opts(a))

  # B1 (strict_no_autostart): with no TUI attached the topic may not launch a daemon, only reuse a live one. A daemon
  # that is gone is then `{:error, :daemon_down}`, which the session reports as `lost` (see Lifecycle.task_result).
  defp ensure_opts(a) do
    opts = Map.to_list(a)
    if Owner.start_allowed?(a[:topic]), do: opts, else: Keyword.put(opts, :launch, false)
  end

  @delivered_read_ms 1_500
  @delivered_limit 1_000

  @doc false
  # E1: the in-flight command ids the old daemon injected into a turn (an `input.delivered` with how `injected` in the
  # topic's event store). Read by the connect task, never by the session process. A failed or slow read gives an
  # empty set: those inputs go out again as before (at least once beats losing a message).
  def delivered_cmds(%{inflight_cmds: []}), do: MapSet.new()

  def delivered_cmds(%{topic: topic, inflight_cmds: cmds}) do
    wanted = MapSet.new(cmds)

    case Polianka.EventStore.Reader.of_type(
           Polianka.Topic.Store.name(topic),
           topic,
           "input.delivered",
           @delivered_limit,
           @delivered_read_ms
         ) do
      {:ok, evs} ->
        for %{"payload" => %{"cmd_id" => c, "how" => "injected"}} <- evs,
            MapSet.member?(wanted, c),
            into: MapSet.new(),
            do: c

      other ->
        Logger.warning(
          "session #{topic}: delivered inputs not read (#{inspect(other, limit: 5)}), in-flight inputs go out again"
        )

        MapSet.new()
    end
  end

  # Idle, nothing in flight, no background task: replace a daemon whose binary
  # is no longer the configured one. The Conn stays (detach, not stop), so
  # the pair is not restarted and the budget is not charged; `connecting`
  # launches the new binary and reattaches by jsid with the same tools.
  def maybe_swap(d, actions) do
    bin = H.binary(d.jcode_bin)
    # cheap checks first: the /proc scan (child_procs) and the swarm file read only run for a daemon
    # that is already known to be stale, not on every 5 s tick of every idle session
    quiet = fn ->
      MapSet.size(d.bg) == 0 and :queue.is_empty(d.follow_ups) and :queue.is_empty(d.accept_q) and
        not live_swarm?(d) and H.child_procs(d.run) == []
    end

    # a kernel, background job or server the session started still runs in this daemon: keep it
    if d.jsid != nil and H.stale_binary?(d.run, bin) and quiet.() do
      Logger.info("session #{d.id}: jcode binary changed (#{bin}), replacing idle daemon")
      Metrics.event(d.id, :binary_swap, %{bin: bin, from: H.launched_binary_id(d.run), to: H.binary_id(bin)})
      :ok = H.detach(d.conn)
      H.reap(d.run)
      Persist.write_state(d, :idle)
      {:next_state, :connecting, %{d | swaps: d.swaps + 1}, [{{:timeout, :bin_check}, :cancel}]}
    else
      {:keep_state_and_data, actions}
    end
  end

  # A coordinator waiting on its headless swarm workers looks idle, but the
  # workers run inside this daemon: reaping it kills them (and their Jobs rows).
  @doc false
  def live_swarm?(d) do
    Polianka.Jobs.Sources.swarm_members(d.home, %{})
    |> Enum.any?(fn m -> is_map(m) and m["session_id"] != d.jsid and live_member?(m) end)
  rescue
    _ -> false
  end

  # A helper that reported back and waits idle (status ready, a completion report, a session to report to) is
  # finished, not running: jcode reaps such a worker itself after 30 idle minutes, and until then it must not hold
  # the daemon, an idle swap or a build relaunch. Every other running or idle member still counts.
  @doc false
  def live_member?(m) when is_map(m) do
    Polianka.Jobs.Core.swarm_status(m["status"]) in ["running", "idle"] and not reported_back?(m)
  end

  def reported_back?(m) do
    m["status"] == "ready" and m["role"] != "coordinator" and
      is_binary(m["report_back_to_session_id"]) and m["report_back_to_session_id"] != "" and
      ToolSetup.present?(m["latest_completion_report"])
  end

  # the topic folder (holds .pi/hub.json and dev/): nearest ancestor of the cwd with .pi/hub.json
  @doc false
  def topic_folder(nil), do: nil

  def topic_folder(cwd) do
    dir = Path.expand(cwd)

    cond do
      File.regular?(Path.join([dir, ".pi", "hub.json"])) -> dir
      Path.dirname(dir) == dir -> nil
      true -> topic_folder(Path.dirname(dir))
    end
  end

  # one line per connect: total, and how it splits into daemon (ensure/launch) and handshake (hello to subscribe)
  def log_connected(id, how) do
    {step, t} = Process.get(:connect_step, {:start, now()})
    t0 = Process.get(:connect_t0, t)
    {daemon_ms, hs_ms} = if step == :daemon, do: {t - t0, now() - t}, else: {now() - t0, 0}
    lvl = if now() - t0 > 2_000, do: :warning, else: :info

    Logger.log(
      lvl,
      "session #{id}: connected in #{now() - t0} ms (daemon #{daemon_ms}, handshake #{hs_ms}, #{inspect(how)})"
    )
  end

  @doc false
  def settle_steers(d, :launched), do: Map.put(d, :steers, [])
  def settle_steers(d, _how), do: d

  def connected(d, info, how, delivered \\ MapSet.new()) do
    # first, so the edge reads the session row before this connection's first request can be adopted into it; prompts
    # wait until it has made jcode run the row's model and effort (Delivery.model_hold?/1)
    hold = HostDeps.connected(d.id, how)
    d = d |> Map.put(:model_hold, hold) |> Delivery.reply_waiters(:ok)
    # a connect ends the "starting up" state the edge published: the session is working or idle from here on
    was_errored = Map.get(d, :resumed_from_error) == true or match?({"errored", _}, Map.get(d, :last_status))
    saved = Persist.read_state(d) || %{}

    d =
      %{d | jsid: info.jsid, info: info, pending_tools: info.tools_pending, daemon_fails: 0}
      |> Map.put(:errored_attempts, 0)
      |> Map.put(:resumed_from_error, nil)

    log_attach(d, info, how, saved)
    d = relaunch_notes(d, info, how, saved)
    busy = info.tools_pending != nil or info.attached_status in ["running", "busy"]
    state = if busy, do: :working, else: :idle
    d = Fanout.put_status(d, if(busy, do: {"working", "turn running"}, else: {"idle", if(was_errored, do: "resumed")}))
    d = recover(d, info, how, saved, busy, delivered)
    # a steer is only pending inside the daemon it was handed to: a relaunched daemon has none, and what was in flight
    # went back to the follow-ups above, so listing it as a steer too would show it twice and demote it into a
    # second copy at the turn end (a reattach to the same daemon keeps the list: that daemon still holds them)
    d = settle_steers(d, how)
    d = d |> Map.put(:interrupted, nil) |> Map.put(:clean_exit, false) |> Map.put(:save_req, nil) |> Resume.mark_saved()
    d = History.adopt_check(d, saved)
    Persist.write_state(d, state)
    res = if state == :idle, do: Delivery.kick_follow_up(d), else: {:next_state, state, Delivery.flush_steers(d)}
    Delivery.with_model_hold_timer(res, hold)
  end

  defp log_attach(d, info, how, saved) do
    if Map.get(info, :sent_tools), do: ToolSetup.write_tools(d.home, d.id, info.sent_tools)

    if Map.get(info, :rebound_prev),
      do:
        Logger.info(
          "session #{d.id}: busy reattach took tools back with the previous config; new config after the turn"
        )

    if why = Map.get(info, :rebind_failed) do
      Logger.error(
        "session #{d.id}: busy reattach could not take the tools back (#{why}); hub tools fail until the turn ends, then the config is applied again"
      )

      Metrics.event(d.id, :tools_rebind_failed, %{why: why})
    end

    Metrics.event(d.id, :connected, %{daemon: how, reattach: info.reattach, resumed: saved["jsid"] != nil})
    log_connected(d.id, how)
  end

  defp relaunch_notes(d, info, how, saved) do
    # daemon died with a turn in flight: that turn is lost, say so once. An intended relaunch (an
    # access grant) is not a failure: the resume note below continues the turn.
    relaunch = if is_binary(saved["relaunch"]), do: saved["relaunch"]

    if relaunch,
      do:
        Logger.info(
          "session #{d.id}: relaunched on purpose (#{relaunch}); resuming#{if saved["working"], do: " the cut turn", else: ""}"
        )

    d = d |> Map.put(:relaunch, nil) |> Acks.connected(info)
    # a turn in flight across this connect is a reload turn: if the daemon ends it with a failure, Turns.finish_turn/4
    # closes it as a cut (resumed with one poke), not as a failed turn
    d = if saved["working"] == true, do: Map.put(d, :reload_turn, true), else: d

    # a relaunched daemon cost the turn: it closes as a cut, never as a failed turn;
    # the resume poke below is the only poke
    d =
      if Resume.lost_turn?(saved, how),
        do:
          Fanout.fanout(d, %{
            "ev" => "turn_stopped",
            "reason" => "failure",
            "message" => "the jcode daemon was restarted mid-turn",
            "id" => "#{info.jsid}:turn_stopped:#{d.turns}"
          }),
        else: d

    d = if how == :launched and saved["jsid"] != nil, do: Resume.queue_resume(d, saved), else: d
    d = Map.put(d, :cut_poke, false)
    d = if how in [:launched, :respec], do: Turns.lost_notice(d, H.take_lost_note(d.run)), else: d
    # C20 (TS subagents.hostRestarted): a relaunched daemon runs no bg task or swarm member any more
    case Resume.reconcile_event(d, saved, how) do
      nil -> d
      ev -> Fanout.publish(d, ev)
    end
  end

  defp recover(d, info, how, saved, busy, delivered) do
    # R8: inputs sent but unconfirmed when we went down; a busy reattached turn will settle them itself
    d =
      if Map.get(d, :inflight, []) != [] and (how == :launched or not busy),
        do: Msg.recover_inputs(d, how, saved["working"] == true, delivered),
        else: d

    # R13: one recovery note for watchers
    if saved["jsid"] != nil and saved["clean"] != true,
      do:
        Fanout.fanout(d, %{
          "ev" => "recovery_briefing",
          "daemon" => to_string(how),
          "interrupted" => saved["interrupted"],
          "inflight" => length(Map.get(d, :inflight, [])),
          "id" => "#{info.jsid}:recovery:#{d.turns}"
        }),
      else: d
  end
end
