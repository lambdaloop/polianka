defmodule Polianka.Session.Server.Lifecycle do
  @moduledoc "State enter handlers and connect-task events of a session (connecting, errored, idle)."

  require Logger
  import Polianka.Session.Server.Base
  alias Polianka.Harness.H
  alias Polianka.Metrics
  alias Polianka.Session.Server.{Connect, Delivery, Fanout, Persist, Retry}
  alias Polianka.TopicNode.HubSessions

  @max_daemon_starts 3

  # ------------------------------------------------------------ state enter

  def enter(:connecting, d), do: enter_connecting(d)
  def enter(:errored, d), do: enter_errored(d)
  def enter(:idle, d), do: {:keep_state_and_data, [{{:timeout, :bin_check}, d.bin_check_ms, :check}]}
  def enter(_state, _d), do: :keep_state_and_data

  defp enter_connecting(d) do
    me = self()
    conn = d.conn
    args = Connect.connect_args(d)
    wait = d.backoff_ms

    task =
      Task.Supervisor.async_nolink(Polianka.Tasks, fn ->
        if wait > 0, do: Process.sleep(wait)
        Connect.connect(%{args | deadline: args.deadline + wait}, conn, me)
      end)

    Process.put(:connect_step, {:start, now()})
    Process.put(:connect_t0, now())

    # the chat's "Starting up" row lasts from this connect until connected/3 publishes the settled state: same process, so the order holds
    # the starting publish overwrites an errored status: remember it so the resume says so (connected/3)
    d = if match?({"errored", _}, Map.get(d, :last_status)), do: Map.put(d, :resumed_from_error, true), else: d
    d = if match?({"starting", _}, Map.get(d, :last_status)), do: d, else: Fanout.put_status(d, {"starting", nil})
    # Progress, not a flat deadline: every finished connect step (daemon ready, handshake...) re-arms the
    # stall timer, so a connect that is slow but moving is never killed and restarted from scratch (which
    # threw its progress away and looped forever on a busy host). The state timeout is the hard cap.
    {:keep_state, %{d | task: task, backoff_ms: 0},
     [
       {:state_timeout, d.connect_ms * 4 + wait, :connect_deadline},
       {{:timeout, :connect_stall}, d.connect_ms + wait, :stall}
     ]}
  end

  # audit R7: errored is not terminal. A transient cause (restart budget, daemon start failures)
  # is retried with exponential backoff and jitter (30 s -> 30 min); the attempt count is persisted
  # so a supervisor restart does not reset it. A missing binary, a bad cwd or a lost adopted session stays parked.
  defp enter_errored(d) do
    Metrics.event(d.id, :errored, %{why: inspect(d.why)})
    # the session row says errored (with why), never the stale "stopped" of before a resume
    d = Fanout.put_status(d, {"errored", Retry.short_reason(d.why)})
    d = Delivery.reply_waiters(d, {:error, Retry.short_reason(d.why)})
    # C40: the final launch failure reports errored (TS setErrored + errored report), once per errored run
    d =
      if match?({:daemon_start, _}, d.why) and Map.get(d, :errored_attempts, 0) == 0,
        do:
          Fanout.fanout(d, %{
            "ev" => "launch_failed",
            "reason" => inspect(d.why),
            "name" => Map.get(d, :name),
            "role" => d.role && to_string(d.role),
            "id" => "#{d.id}:launch_failed:#{System.system_time(:millisecond)}"
          }),
        else: d

    errored_plan(d, Retry.retry_plan(d))
  end

  defp errored_plan(d, {:stop, why}) do
    {:keep_state,
     Fanout.fanout(d, %{
       "ev" => "session_errored",
       "reason" => inspect(d.why),
       "status" => "errored",
       "retry" => false,
       "permanent" => why
     })}
  end

  defp errored_plan(d, {:retry, ms}) do
    n = Map.get(d, :errored_attempts, 0)
    at = System.system_time(:millisecond) + ms
    Logger.warning("session #{d.id}: errored (#{inspect(d.why)}), retry #{n + 1} in #{ms} ms")

    d =
      Fanout.fanout(d, %{
        "ev" => "session_errored",
        "reason" => inspect(d.why),
        "status" => "errored",
        "retry" => true,
        "attempt" => n + 1,
        "retry_in_ms" => ms,
        "next_attempt_at" => iso(at)
      })

    {:keep_state, Map.put(d, :next_attempt_at, at), [{{:timeout, :errored_retry}, ms, :retry}]}
  end

  # ------------------------------------------------------------ connect task events

  def task_result(ref, result, d) do
    Process.demonitor(ref, [:flush])
    d = %{d | task: nil}

    case result do
      {:ok, sock, info, how, delivered} ->
        adopt_connected(d, sock, info, how, delivered)

      {:error, {:daemon, {:error, :daemon_down}}} ->
        # B1 strict_no_autostart: no TUI holds the topic, so the dead daemon is not relaunched: the session is lost
        # and stays parked until the topic is opened again (Strict.resume_lost on the first attach)
        Logger.info("session #{d.id}: its daemon is gone and no TUI holds the topic: lost, not relaunching")
        {:next_state, :errored, %{d | why: {:lost, "daemon gone: open the topic to resume"}}}

      {:error, {:daemon, why}} ->
        daemon_failed(d, why)

      {:error, :no_tool_gate} ->
        Logger.error("session #{d.id}: this jcode build lacks session_tool_gate, parking")
        {:next_state, :errored, %{d | why: {:no_tool_gate, d.jsid}}}

      {:error, :unknown_session} when d.adopted ->
        # an adopted session (imported from an older home) keeps its jcode session: never start a fresh one
        Logger.warning("session #{d.id}: adopted jcode session #{d.jsid} is gone, parking (no fresh session)")
        {:next_state, :errored, %{d | why: {:attach_failed, d.jsid}}}

      {:error, :unknown_session} ->
        if HubSessions.hub_era?(d.id, Persist.state_file(d), d.jsid),
          do: hub_era_gone(d),
          else: start_over(d)

      {:error, why} ->
        Retry.connect_errored(d, {:connect_failed, why})
    end
  end

  # a topic node's hub-era jcode session (moved with the topic) is never swapped for a fresh one: park, named
  defp hub_era_gone(d) do
    Logger.error(
      "session #{d.id}: hub-era jcode session #{d.jsid} is unknown to this node's jcode " <>
        "(#{Path.join([d.home || "?", "sessions", "#{d.jsid}.json"])}): parking, no fresh session"
    )

    {:next_state, :errored, %{d | why: {:attach_failed, d.jsid}}}
  end

  # jcode lost the session (fresh daemon home): start over, report the turn lost
  defp start_over(d) do
    Persist.write_state(%{d | jsid: nil})
    {:repeat_state, %{d | jsid: nil}}
  end

  # the adopt call can time out or find the conn gone: that is a failed connect (retried), not a crash
  defp adopt_connected(d, sock, info, how, delivered) do
    case adopt(d, sock, info) do
      :ok ->
        Connect.connected(d, info, how, delivered)

      {:error, reason} ->
        Logger.warning("session #{d.id}: adopting the connection failed: #{inspect(reason)}")
        Retry.connect_errored(d, {:connect_failed, {:adopt, reason}})
    end
  end

  defp adopt(d, sock, info) do
    case H.adopt(d.conn, sock, info, self()) do
      :ok -> :ok
      other -> {:error, other}
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp daemon_failed(d, why) do
    n = d.daemon_fails + 1
    Logger.warning("session #{d.id}: daemon start failed (#{n}/#{@max_daemon_starts}): #{inspect(why)}")
    # C40: a failed launch is retried after a short pause (TS launchRetryMs), not in a tight loop;
    # a missing binary or a bad cwd parks at once (retrying cannot fix it)
    cond do
      n >= @max_daemon_starts or Retry.permanent_cause(d) != nil ->
        {:next_state, :errored, %{d | daemon_fails: n, why: {:daemon_start, why}}}

      true ->
        {:repeat_state, Map.put(%{d | daemon_fails: n, backoff_ms: Retry.launch_retry_ms()}, :launch_retried, true)}
    end
  end

  def task_down(why, d), do: Retry.connect_errored(%{d | task: nil}, {:connect_crashed, why})

  def connect_deadline(d) do
    if d.task, do: Task.Supervisor.terminate_child(Polianka.Tasks, d.task.pid)

    Logger.warning(
      "session #{d.id}: connect hard cap hit after step #{inspect(elem(Process.get(:connect_step, {:none, 0}), 0))}"
    )

    Retry.connect_errored(%{d | task: nil}, :connect_timeout)
  end

  # no connect step finished for connect_ms: the task is stuck
  def connect_stall(d) do
    if d.task, do: Task.Supervisor.terminate_child(Polianka.Tasks, d.task.pid)
    {step, _} = Process.get(:connect_step, {:none, 0})
    Logger.warning("session #{d.id}: connect stalled for #{d.connect_ms} ms after step #{inspect(step)}")
    Retry.connect_errored(%{d | task: nil}, :connect_timeout)
  end

  # a connect step finished: log its duration, re-arm the stall timer
  def connect_step(step, :connecting, d) do
    {prev, t0} = Process.get(:connect_step, {:start, now()})
    ms = now() - t0
    Process.put(:connect_step, {step, now()})

    if ms > 2_000,
      do: Logger.warning("session #{d.id}: connect step #{prev} took #{ms} ms"),
      else: Logger.debug("session #{d.id}: connect step #{prev} took #{ms} ms")

    {:keep_state_and_data, [{{:timeout, :connect_stall}, d.connect_ms, :stall}]}
  end

  def connect_step(_step, _st, _d), do: :keep_state_and_data
end
