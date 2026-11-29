defmodule Polianka.Session.Server.Gate do
  @moduledoc "The tool gate and Polianka tool execution for a session: decisions, custom tool runs and replies."

  require Logger
  alias Polianka.Harness.H
  alias Polianka.Harness.Jcode.Acks
  alias Polianka.Metrics
  alias Polianka.Session.Server.{Fanout, ToolSetup}

  @git_timeout_ms 2_000

  # Polianka hub tools run off the session process. The tool context is built inside the tool task, not here:
  # building it reads the file system (topic folder lookup), and a slow disk must stall one call, never the
  # session's messages or its reply backstop (armed below, before the task's answer can be due).
  # Tools.call keeps its own reply budget (< 10 s).
  def run_custom(d, cid, name, input) do
    key = ToolSetup.call_key(d, cid)
    snap = ToolSetup.ctx_snapshot(d)

    t =
      Task.Supervisor.async_nolink(Polianka.Tasks, fn ->
        ctx =
          snap
          |> ToolSetup.tool_ctx()
          |> Map.put_new(:call_id, key)
          |> Map.put_new(:catalog, fn -> ToolSetup.catalog_rows(snap.id) end)
          |> Polianka.Tools.Ctx.with_hosts()

        Polianka.Tools.call(ctx, name, input || %{})
      end)

    # backstop under jcode's 120 s callback timeout: the agent always gets an answer from us
    Process.send_after(self(), {:tool_deadline, t.ref, t.pid, name}, Acks.deadline_ms(d, name, tool_deadline_ms()))
    Acks.arm_progress(d, t.ref)
    %{d | tool_tasks: Map.put(d.tool_tasks || %{}, t.ref, cid)}
  end

  @doc false
  def tool_deadline_ms, do: Polianka.Config.get(:tool_deadline_ms)

  def custom_reply(d, cid, result) do
    case custom_output(result) do
      {out, nil} -> H.tool_result(d, cid, out)
      {out, err} -> H.tool_result(d, cid, out, err)
    end
  end

  def custom_output({:ok, %{} = r}) do
    text = r["text"] || ""

    case r["details"] do
      d when d in [nil, %{}] -> {text, nil}
      d -> {JSON.encode!(%{"text" => text, "details" => d}), nil}
    end
  rescue
    _ -> {inspect(r, limit: 50), nil}
  end

  def custom_output({:error, e}), do: {"", err_text(e)}
  def custom_output(other), do: {"", "unexpected tool result #{inspect(other, limit: 10)}"}

  def err_text(e) when is_binary(e) and e != "", do: e
  def err_text(e), do: inspect(e, limit: 20)

  # gated tool calls waiting on the history read run now, in order
  def run_gated(d) do
    {calls, d} = {d.gated, %{d | gated: []}}
    Enum.reduce(calls, d, fn {cid, name, input}, acc -> run_custom(acc, cid, name, input) end)
  end

  @doc """
  Run a Guard call fail-closed: an exception, exit or throw, or a result
  other than `:allow` / `{:block, reason}` (or `{:check_tracked, path}` when
  `tracked_ok?`), becomes `{:block, "guard error"}`.
  """
  def safe_decide(f, tracked_ok? \\ false) do
    case f.() do
      :allow ->
        :allow

      {:block, why} when is_binary(why) ->
        {:block, why}

      {:check_tracked, path} when tracked_ok? and is_binary(path) ->
        {:check_tracked, path}

      other ->
        Logger.error("guard: unexpected result #{inspect(other, limit: 20)}")
        {:block, "guard error"}
    end
  catch
    kind, why ->
      Logger.error("guard: #{Exception.format(kind, why, __STACKTRACE__)}")
      {:block, "guard error"}
  end

  def unknown_tool(d, cid, name) do
    H.tool_result(d, cid, "", "unknown custom tool #{name}")

    {:keep_state, d}
  end

  # X7: the gated call (tool, call id, command or path) a guard.decision names
  def gate_info(inp) when is_map(inp) do
    i = if is_map(inp["input"]), do: inp["input"], else: %{}
    cmd = Enum.find_value(~w(command code path file_path), "", fn k -> if is_binary(i[k]), do: i[k] end)
    %{"tool" => inp["tool"], "tool_call_id" => inp["tool_call_id"] || inp["call_id"], "cmd" => cmd}
  end

  def gate_info(_), do: %{}

  # C29 (TS children.ts tool_execution_start -> studiort.begin): a studio session's first
  # bash/write/edit of a turn checkpoints the working tree before the tool runs
  @doc """
  `studio_checkpoint/1` in its own task with a time cap: the gated tool call waits for it, so a hung snapshot
  or a runtime that does not answer must not hold the call (and the turn) forever. Gives up with a warning.
  """
  def bounded_checkpoint(id, ms \\ 60_000, fun \\ &studio_checkpoint/1) do
    task = Task.Supervisor.async_nolink(Polianka.Tasks, fn -> fun.(id) end)

    case Task.yield(task, ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, open} ->
        open

      other ->
        Logger.warning(
          "session #{id}: studio checkpoint gave up (#{inspect(other, limit: 3)}); the tool runs without one"
        )

        nil
    end
  end

  @doc false
  def studio_checkpoint(id, runtime \\ Polianka.Edge.Runtime) do
    case Polianka.Edge.Runtime.studio_checkpoint(runtime, id) do
      {:snap, cwd} ->
        open =
          try do
            Polianka.Studio.Turns.begin(cwd)
          rescue
            e ->
              Logger.warning("session #{id}: studio checkpoint: #{Exception.message(e)}")
              nil
          end

        Polianka.Edge.Runtime.studio_opened(runtime, id, open)
        open

      _ ->
        nil
    end
  end

  @doc false
  # X7 (TS guardrt emitDecision / root holdOrReadOnly): a blocked gate call as a guard_decision link event
  def guard_decision_event(sid, gi, why) do
    cmd = gi["cmd"] || ""
    check = gi["check"] || "policy"

    %{
      "ev" => "guard_decision",
      "sid" => sid,
      "id" => "#{sid}:guard:#{System.unique_integer([:positive])}",
      "tool" => gi["tool"],
      "tool_call_id" => gi["tool_call_id"],
      "check" => check,
      "decision" => "blocked",
      "cmd_excerpt" => String.slice(cmd, 0, 200),
      "reason" => why
    }
  end

  def gate_reply(d, cid, t0, decision, kind, gi) do
    decision =
      case decision do
        :allow -> :allow
        {:block, w} when is_binary(w) -> {:block, w}
        _ -> {:block, "guard error"}
      end

    out =
      case decision do
        :allow -> %{allow: true}
        {:block, why} -> %{allow: false, reason: why}
      end

    H.tool_result(d, cid, JSON.encode!(out))
    us = System.monotonic_time(:microsecond) - t0
    Metrics.gate(d.id, kind, us)

    {dec, why} =
      case decision do
        :allow -> {"allow", nil}
        {:block, r} -> {"block", r}
      end

    Metrics.event(d.id, :gate_decision, %{decision: dec, reason: why, kind: kind, us: us})
    if dec == "block", do: Fanout.fanout(d, guard_decision_event(d.id, gi, why)), else: d
  end

  # git ls-files under coreutils timeout (<3 s): the OS kills a hung git.
  def git_tracked(git, path) do
    secs = max(div(@git_timeout_ms, 1000), 1)

    case System.cmd(
           "timeout",
           [
             "-s",
             "KILL",
             "#{secs}",
             git,
             "-C",
             Path.dirname(path),
             "ls-files",
             "--error-unmatch",
             "--",
             Path.basename(path)
           ],
           stderr_to_stdout: true,
           env: []
         ) do
      {_, 0} -> true
      {_, c} when c in [124, 137] -> :timeout
      _ -> false
    end
  end
end
