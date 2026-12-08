defmodule Polianka.Records.Requests.SessionRun do
  @moduledoc """
  Owner reconciler for the `session_run` wanted kind: whether a session should run. Id is the session id; the
  wanted half (deciders lili, manager, session, hub) carries `data["run"]` = `running` | `paused` | `stopped`,
  the lifecycle command that asked for it (`data["cmd"]`: complete_session, kill, resume, pause, reopen_session,
  release) and its id (`data["cmd_id"]`). `Polianka.Records.Requests.RunGate` writes it for every such command the
  topic node takes from outside; the owner (`node:<topic>`) applies the command.

  Each wanted version is applied once (edge, not level): a seen half `ok` or `refused` at the wanted version means
  done, so a session that something else starts or stops later (a prompt that resumes it, a relaunch) is never
  fought back. The command runs marked `records_request`, so the gate does not write it again, through lane A's
  `Polianka.Machine.Daemon` guards (`Polianka.Records.Requests.Edge`). Seen `ok` carries `data["reply"]` (the
  command's reply) and `data["cmd_id"]`; a command the runtime refuses is seen `refused` with the reason and is
  not retried (the old command's answer). A pass that dies between the apply and the seen write applies the
  command again on the next pass (lifecycle commands are idempotent or refuse the repeat). A want not applied
  within 15 minutes (the node was down) is seen `refused` "stale" and never applied late.

  An ending record (the topic or the session ended, rule 8) stops the session and is seen `gone`.

  Effects (`state.fx`, default `World`): `status/1` (-> "running" | "paused" | "stopped" | "unknown"),
  `apply/3` (sid, run, cmd -> `{:ok, reply}` | `{:error, why}`), `stop/2`, optional `daemons/1` (seen
  `data["daemons"]` after an apply, the SingleDaemon monitor's field).
  """

  use Polianka.Records.Reconciler

  require Logger

  alias Polianka.Records.{Record, Requests, Store}

  @kind "session_run"
  @runs ~w(running paused stopped)
  @stale_ms 15 * 60_000

  def kind, do: @kind
  def runs, do: @runs

  @doc "Write what `writer` wants for session `sid`: `run` in #{inspect(@runs)}; `extra` merges into data."
  def want(store, writer, topic, sid, run, extra \\ %{}) when run in @runs do
    data = Map.merge(%{"run" => run, "session" => sid}, Map.new(extra, fn {k, v} -> {to_string(k), v} end))
    Store.want(store, writer, @kind, sid, %{topic: topic, owner: Requests.owner(topic), data: data})
  end

  @doc "True when the seen half answers the wanted version (`ok`, `refused` or `gone`): nothing left to apply."
  def applied?(%Record{version: v}, %Record{seen_version: v, state: st}) when st in ~w(ok refused gone), do: true
  def applied?(_w, _s), do: false

  @impl true
  def fetch(_key, _state), do: {:ok, :deferred}

  @impl true
  def reconcile(%{wanted: %Record{state: "ending"} = w}, _actual, state),
    do: ending(w, Requests.fx(state, __MODULE__.World))

  def reconcile(%{wanted: %Record{} = w, seen: s}, _actual, state) do
    cond do
      applied?(w, s) -> :skip
      stale?(w) -> {:seen, "refused", "stale: not applied within #{div(@stale_ms, 60_000)} minutes", base(w)}
      true -> act(w, Requests.fx(state, __MODULE__.World))
    end
  end

  def reconcile(_pair, _actual, _state), do: :skip

  defp stale?(%Record{updated_ms: t}), do: is_integer(t) and t > 0 and System.os_time(:millisecond) - t > @stale_ms

  # by construction: the apply goes through `Polianka.Machine.Daemon`, whose start refuses without the
  # session's lease (StartOnlyLeased) and whose stop refuses while a tool runs (NoKillMidTool)
  defp act(%Record{data: d} = w, fx) do
    Polianka.Records.Monitors.watch(["NoKillMidTool", "StartOnlyLeased"])
    run = run_of(d)
    cmd = command(w, run)
    Logger.info("session_run #{w.id}: #{cmd["op"]} (cmd #{d["cmd_id"]}, v#{w.version})")

    case fx.apply(w.id, run, cmd) do
      {:ok, reply} -> {:ok, "applied " <> cmd["op"], base(w) |> Map.put("reply", reply) |> daemons(fx, w.id)}
      {:error, why} -> {:seen, "refused", to_string(why), base(w)}
    end
  end

  # daemons: how many daemons this machine runs for the session after the apply, the SingleDaemon monitor's field
  # (`Polianka.Machine.Daemon` reserves one per session, so at most one by construction)
  defp daemons(data, fx, sid) do
    if function_exported?(fx, :daemons, 1), do: Map.put(data, "daemons", fx.daemons(sid)), else: data
  end

  defp run_of(d), do: if(d["run"] in @runs, do: d["run"], else: "running")
  defp base(%Record{data: d}), do: %{"run" => run_of(d), "cmd_id" => d["cmd_id"]}

  # the command that asked, or the plain one for the run; always for this session and marked as the runner's own
  defp command(%Record{data: d} = w, run) do
    (d["cmd"] || default_cmd(run))
    |> Map.merge(%{"session" => w.id, "records_request" => "session_run:" <> w.id})
    |> Map.put_new("topic", w.topic)
  end

  defp default_cmd("running"), do: %{"op" => "resume", "wait" => false}
  defp default_cmd("paused"), do: %{"op" => "pause"}
  defp default_cmd("stopped"), do: %{"op" => "complete_session"}

  defp ending(w, fx) do
    gone = {:seen, "gone", "ended", %{"run" => "stopped"}}

    if fx.status(w.id) in ["stopped", "unknown"] do
      gone
    else
      case fx.stop(w.id, "ended") do
        {:error, why} -> {:error, "stop failed: " <> to_string(why)}
        _ -> gone
      end
    end
  end

  @impl true
  def finish(_pair, :skip, _ctx), do: {:ok, :unchanged}
  def finish(pair, result, ctx), do: Polianka.Records.Reconciler.write_result(pair, result, ctx)
end

defmodule Polianka.Records.Requests.SessionRun.World do
  @moduledoc """
  Real effects of `session_run`: the runtime row status read, and one lifecycle command applied through lane A's
  daemon guards (`Polianka.Records.Requests.Edge`): a start for `running`, a stop otherwise.
  """

  alias Polianka.Records.Requests.Edge

  def status(sid) do
    case Edge.status(sid) do
      nil -> "unknown"
      s when s in ~w(starting live) -> "running"
      "paused" -> "paused"
      _ -> "stopped"
    end
  end

  @doc "Daemons running `sid` here: lane A's daemon entry when it is up, else the runtime row (0 or 1)."
  def daemons(sid) do
    daemon = Module.safe_concat(["Polianka", "Machine", "Daemon"])

    cond do
      is_pid(Process.whereis(daemon)) and daemon.running?(sid) -> 1
      is_pid(Process.whereis(daemon)) -> 0
      status(sid) == "running" -> 1
      true -> 0
    end
  rescue
    ArgumentError -> if status(sid) == "running", do: 1, else: 0
  catch
    :exit, _ -> 0
  end

  def apply(sid, "running", cmd),
    do: Edge.start(sid, fn -> Edge.apply_cmd(cmd) end, fn -> Edge.start_allowed?(cmd["topic"]) end)

  def apply(sid, run, cmd), do: Edge.stop(sid, run, fn -> Edge.apply_cmd(cmd) end)

  def stop(sid, why) do
    op = if why == "paused", do: "pause", else: "complete_session"
    Edge.stop(sid, why, fn -> Edge.apply_cmd(%{"op" => op, "session" => sid}) end)
  end
end
