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
  not retried (the old command's answer).

  Once per command id (rule 5, `OneRunEach`): before the apply the pass writes seen `pending` with the command's
  `effect_key` (`session_run:<sid>:<cmd_id>`) and `started_v`. A later pass that finds that note for the same
  version (the first pass outlived the runner's timeout, or crashed after the apply) never applies again: it
  answers `ok` when the session's status already matches the run, stays `pending` while the apply may still land
  (`confirm_ms`, default 2 minutes from the start), and is seen `refused` with the reason after that.

  A want is applied by its `deadline_ms` (the gate sets 15 minutes; a want without one: 15 minutes after it was
  written). Past it (the node was down) it is seen `refused` "stale" with the reason and never applied late: the
  caller asked for something then, not now, and the reason is what it reads (`DeadlineHasReason`).

  A stop (pause, kill, complete) on a busy session (a turn runs or it waits on an ask: recs.qnt `canStop` needs
  `not(busy)`, and an ask is only made inside a turn) is not applied and not refused: seen stays `pending`
  "waiting: session busy" and the runner asks again every `pending_ms` until the session is idle or the deadline
  passes (then `refused` stale, with the reason).

  An ending record (the topic or the session ended, rule 8) stops the session and is seen `gone`.

  Effects (`state.fx`, default `World`): `status/1` (-> "running" | "paused" | "stopped" | "unknown"),
  `apply/3` (sid, run, cmd -> `{:ok, reply}` | `{:error, :busy}` | `{:error, why}`), `stop/2`, optional `daemons/1` (seen
  `data["daemons"]` after an apply, the SingleDaemon monitor's field).
  """

  use Polianka.Records.Reconciler

  require Logger

  alias Polianka.Records.{Record, Requests, Store}

  @kind "session_run"
  @runs ~w(running paused stopped)
  @stale_ms 15 * 60_000
  @confirm_ms 120_000

  def kind, do: @kind
  def runs, do: @runs
  def stale_ms, do: @stale_ms

  @doc """
  Write what `writer` wants for session `sid`: `run` in #{inspect(@runs)}; `extra` merges into data, except its
  atom keys `:expect` and `:deadline_ms`, which are the store's fields.
  """
  def want(store, writer, topic, sid, run, extra \\ %{}) when run in @runs do
    {fields, extra} = Map.split(extra, [:expect, :deadline_ms])

    data = Map.merge(%{"run" => run, "session" => sid}, Map.new(extra, fn {k, v} -> {to_string(k), v} end))
    Store.want(store, writer, @kind, sid, Map.merge(fields, %{topic: topic, owner: Requests.owner(topic), data: data}))
  end

  @doc "True when the seen half notes that the pass started applying the wanted version (see moduledoc)."
  def started?(%Record{version: v, data: d}, %Record{data: %{"started_v" => v, "started" => cid}}),
    do: cid == d["cmd_id"]

  def started?(_w, _s), do: false

  @doc "True when the seen half answers the wanted version (`ok`, `refused` or `gone`): nothing left to apply."
  def applied?(%Record{version: v}, %Record{seen_version: v, state: st}) when st in ~w(ok refused gone), do: true
  def applied?(_w, _s), do: false

  @impl true
  def fetch(_key, _state), do: {:ok, :deferred}

  @impl true
  def reconcile(%{wanted: %Record{state: "ending"} = w}, _actual, state),
    do: ending(w, Requests.fx(state, __MODULE__.World))

  def reconcile(%{wanted: %Record{} = w, seen: s}, _actual, state) do
    fx = Requests.fx(state, __MODULE__.World)

    cond do
      applied?(w, s) -> :skip
      started?(w, s) -> confirm(w, s, fx, confirm_ms(state))
      stale?(w) -> stale(w)
      true -> act(w, s, fx, Requests.store_of(state))
    end
  end

  def reconcile(_pair, _actual, _state), do: :skip

  defp deadline(%Record{deadline_ms: d}) when is_integer(d), do: d
  defp deadline(%Record{updated_ms: t}) when is_integer(t) and t > 0, do: t + @stale_ms
  defp deadline(_w), do: nil

  defp stale?(w), do: (d = deadline(w)) != nil and System.os_time(:millisecond) > d

  defp stale(%Record{data: d} = w) do
    why = "stale: not applied by its deadline (#{div(@stale_ms, 60_000)} minutes after it was asked), not applied late"
    Logger.warning("session_run #{w.id}: cmd #{d["cmd_id"]} (v#{w.version}) #{why}")
    {:seen, "refused", why, base(w)}
  end

  defp confirm_ms(%{confirm_ms: ms}) when is_integer(ms), do: ms
  defp confirm_ms(_state), do: @confirm_ms

  # by construction: the apply goes through `Polianka.Machine.Daemon`, whose start refuses without the
  # session's lease (StartOnlyLeased) and whose stop refuses while a tool runs (NoKillMidTool)
  # rule 5: write down that this command is being applied before applying it, so no later pass applies it again
  defp act(%Record{data: d} = w, s, fx, store) do
    Polianka.Records.Monitors.watch(["NoKillMidTool", "StartOnlyLeased"])
    run = run_of(d)
    cmd = command(w, run)
    note = started_note(w, cmd)
    Logger.info("session_run #{w.id}: #{cmd["op"]} (cmd #{d["cmd_id"]}, v#{w.version}, #{note["effect_key"]})")

    case Store.see(store, w.owner, @kind, w.id,
           seen_version: (s && s.seen_version) || 0,
           state: "pending",
           reason: "applying #{cmd["op"]} (cmd #{d["cmd_id"]})",
           data: note
         ) do
      {:ok, _} -> apply_cmd(w, run, cmd, fx, fn why -> unnote(store, w, s, why) end)
      other -> {:error, "in-flight note not written: #{inspect(other)}"}
    end
  end

  defp apply_cmd(w, run, cmd, fx, unnote) do
    case fx.apply(w.id, run, cmd) do
      {:ok, reply} -> {:ok, "applied " <> cmd["op"], base(w) |> Map.put("reply", reply) |> daemons(fx, w.id)}
      # canStop: a busy session is not stopped; nothing was applied, so the note goes and the next pass asks again
      {:error, :busy} -> unnote.(busy_why(cmd["op"]))
      {:error, why} -> {:seen, "refused", to_string(why), base(w)}
    end
  end

  # the note goes here, not in finish: finish skips a seen equal to the one this pass read, the note's stays
  defp unnote(store, w, s, why) do
    fields = [seen_version: (s && s.seen_version) || 0, state: "pending", reason: why, data: base(w)]

    case Store.see(store, w.owner, @kind, w.id, fields) do
      {:ok, _} -> {:pending, why, base(w)}
      other -> {:error, "in-flight note not cleared: #{inspect(other)}"}
    end
  end

  defp busy_why(op), do: "waiting: session busy (a turn runs or it waits on an ask), #{op} when it is idle"

  defp started_note(%Record{data: d} = w, cmd) do
    Map.merge(base(w), %{
      "op" => cmd["op"],
      "started" => d["cmd_id"],
      "started_v" => w.version,
      "started_ms" => System.os_time(:millisecond),
      "effect_key" => "session_run:#{w.id}:#{d["cmd_id"] || "v#{w.version}"}"
    })
  end

  # a pass already started this command: never apply it again; done when the session shows the run
  defp confirm(%Record{data: d} = w, %Record{data: note}, fx, confirm_ms) do
    run = run_of(d)
    op = note["op"] || "command"
    age = System.os_time(:millisecond) - (note["started_ms"] || 0)

    cond do
      matches?(fx.status(w.id), run) ->
        {:ok, "applied #{op} (confirmed after an unfinished pass)", Map.put(base(w), "reply", %{"confirmed" => true})}

      age < confirm_ms ->
        {:pending, "#{op} (cmd #{d["cmd_id"]}) in flight for #{div(age, 1000)} s, not applied again", note}

      true ->
        why = "#{op} started #{div(age, 1000)} s ago and not confirmed (session not #{run}), not applied again"
        Logger.warning("session_run #{w.id}: cmd #{d["cmd_id"]} (v#{w.version}) #{why}")
        {:seen, "refused", why, base(w)}
    end
  end

  defp matches?(status, "stopped"), do: status in ["stopped", "unknown"]
  defp matches?(status, run), do: status == run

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
        {:error, :busy} -> {:pending, busy_why("stop"), %{"run" => "stopped"}}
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
