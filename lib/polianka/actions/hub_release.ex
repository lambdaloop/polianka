defmodule Polianka.Actions.HubRelease do
  @moduledoc """
  A declared action that runs the hub's release (`hot-reload-polianka-elixir`, `restart-polianka-elixir`,
  `deploy`, `relaunch-stale-sessions`, `live-probe`) inside a topic sandbox (POLIANKA_ROLE=topic: no node
  name, no cookie) runs its run step on core
  instead. The step is forwarded as `_hub_run` over the topic's link to core (`Polianka.TopicNode.Link`, a topic
  node has no edge link), and core runs its own fixed script
  (`Polianka.EdgeLink.HubRun`) with its node name and cookie. The cookie never leaves core.

  A start that never left this node (the link was down) is filed as a `reload` request in the topic store
  (`Polianka.Records.Requests.Reload`), pushed to core by `Polianka.Records.Link` when the link is back and run
  there under the same id, or refused once it is older than the start window (`link down past the reload
  deadline`), which fails it and wakes the session that asked. A node without the topic store sends the start
  again within the window. A run core has no record of is sent again while the topic waits, since core starts a
  run only when it has no record.

  Core keeps a durable verdict per request id. A forwarded run whose reply was lost (the link dropped, or core
  restarted with the release) waits for that verdict (`_hub_run_status`) instead of being reported as failed.
  A topic that restarted mid-run asks for it the same way (`status/2`, used by `Polianka.Actions.Runs`).

  Only the run step of those five names is forwarded. Health checks, other actions, and every process
  outside a topic sandbox run locally, as before.
  """

  alias Polianka.Actions.Decl
  alias Polianka.Records.{Record, Requests}
  alias Polianka.Records.Requests.Reload
  require Logger

  @names ~w(hot-reload-polianka-elixir restart-polianka-elixir deploy relaunch-stale-sessions live-probe)
  # the longest a forwarded run is waited for: core's timeout plus a minute
  @wait_ms %{
    "hot-reload-polianka-elixir" => 960_000,
    "restart-polianka-elixir" => 360_000,
    "deploy" => 1_860_000,
    "relaunch-stale-sessions" => 300_000,
    "live-probe" => 180_000
  }
  @poll_ms 5_000
  @status_timeout 30_000
  # a start that provably never left this node is sent again for this long, every @retry_ms
  @start_window_ms 30_000
  @retry_ms 5_000

  @doc "Whether a run of `name` in this node is forwarded to core: a topic sandbox and one of the five names."
  def forwarded?(name), do: topic_sandbox?() and name in @names

  @doc "How long a forwarded run of `name` is waited for, in ms."
  def wait_ms(name), do: Map.get(@wait_ms, name, 960_000)

  @doc "The request id a forwarded run `run` (its run id) is known by on core."
  def request_id(run), do: "hub-run-" <> String.replace(to_string(run), ~r/[^A-Za-z0-9_-]/, "")

  @doc """
  The `exec` for `Polianka.Actions.Runner` (`base` is the normal exec). Opts: `:run` (the run id: the request
  id is then `request_id/1` of it, so a restarted topic can ask for the verdict), `:tool_req`
  (`(frame, timeout) -> {:ok, res} | {:error, term}`, default `Polianka.TopicNode.Link.tool_req/2`),
  `:wait_ms` and `:poll_ms` (tests).
  """
  def exec_for(decl, values, base, opts \\ []) do
    tool_req = opts[:tool_req] || (&Polianka.TopicNode.Link.tool_req/2)

    fn argv, o ->
      if forward?(decl, values, argv) do
        forward(decl, values, o, opts, tool_req)
      else
        base.(argv, o)
      end
    end
  end

  defp forward?(decl, values, argv) do
    topic_sandbox?() and decl.name in @names and argv == Decl.build_argv(decl.run, values)
  end

  defp topic_sandbox?, do: System.get_env("POLIANKA_ROLE") == "topic"

  defp forward(decl, values, o, opts, tool_req) do
    args = forward_args(decl, values)

    rid = if is_binary(opts[:run]), do: request_id(opts[:run]), else: "hub-run-" <> Polianka.EdgeLink.Ulid.generate()
    frame = %{"t" => "tool_req", "req_id" => rid, "tool" => "_hub_run", "args" => args}

    run = %{
      rid: rid,
      frame: frame,
      wait: opts[:wait_ms] || wait_ms(decl.name),
      poll: opts[:poll_ms] || @poll_ms,
      window: opts[:start_window_ms] || @start_window_ms,
      retry: opts[:retry_ms] || @retry_ms,
      began: System.monotonic_time(:millisecond),
      tool_req: tool_req,
      o: o,
      first: nil,
      topic: opts[:topic] || boot_topic(),
      manager: opts[:manager]
    }

    run = Map.put(run, :store, Map.get_lazy(Map.new(opts), :records_store, fn -> node_store(run.topic) end))

    Logger.info("hub run #{rid} (#{decl.name}): start sent to core over the topic link")
    start(run)
  end

  # the action name, its commit (deploy), its dry_run flag (relaunch) and its topic and session (live-probe)
  # travel to core; nothing else does
  defp forward_args(decl, values) do
    base = %{"action" => decl.name}
    base = if is_binary(values["sha"]), do: Map.put(base, "sha", values["sha"]), else: base
    base = if Map.has_key?(values, "dry_run"), do: Map.put(base, "dry_run", values["dry_run"]), else: base

    Enum.reduce(["topic", "session"], base, fn k, acc ->
      if is_binary(values[k]), do: Map.put(acc, k, values[k]), else: acc
    end)
  end

  # A start that provably never left this node (the link was down) is sent again until the window is over. A
  # start that may have left (a lost reply) is not sent again here: the await below asks core for its record.
  defp start(run) do
    reply = call(run.frame, run.wait, run.tool_req)

    cond do
      reply == {:error, :not_sent} and run.store != nil ->
        filed(run)

      reply == {:error, :not_sent} and elapsed(run) < run.window ->
        Logger.warning("hub run #{run.rid}: start not sent, the topic link to core is not up; retry in #{run.retry} ms")
        pause(run.retry)
        start(run)

      reply == {:error, :not_sent} ->
        msg =
          "core never got the request: the topic link to core was not up for #{run.window} ms, " <>
            "so nothing was sent and nothing ran on core"

        Logger.warning("hub run #{run.rid}: #{msg}")
        refused(msg)

      true ->
        case handle(reply, run) do
          {:final, res} -> res
          :wait -> await(%{run | first: reply})
        end
    end
  end

  # The link is down: the run is filed as a reload request in this node's store (recs.qnt `file`, REQ_RECORDS),
  # which `Polianka.Records.Link` pushes when the link is back; core runs it under the same id, or refuses it past
  # its deadline (the window), and the node fails it and wakes the manager. Nothing is sent again from here: the
  # step follows the record and core's verdict until the wait is over.
  defp filed(run) do
    deadline_ms = System.os_time(:millisecond) + run.window - elapsed(run)

    case Reload.file_on_node(run.store, run.topic, run.rid, run.frame["args"], deadline_ms, run.manager) do
      {:ok, _} ->
        Logger.warning("hub run #{run.rid}: the topic link to core is not up, filed as request reload:#{run.rid}")
        follow(run, System.monotonic_time(:millisecond) + run.wait)

      e ->
        Logger.warning("hub run #{run.rid}: filing the reload request failed (#{inspect(e)}), retrying the start")
        pause(run.retry)
        start(%{run | store: nil})
    end
  end

  defp follow(run, deadline) do
    case Requests.get(run.store, "reload", run.rid) do
      %Record{state: s} = r when s in ~w(failed cancelled) -> refused(r.reason || "reload request #{s}")
      _ -> follow_core(run, deadline)
    end
  end

  defp follow_core(run, deadline) do
    case poll(run.rid, run.tool_req) do
      {:done, d} ->
        Reload.settle(run.store, run.topic, run.rid, d)
        result(d, run.o)

      _ ->
        follow_on(run, deadline)
    end
  end

  defp follow_on(run, deadline) do
    if System.monotonic_time(:millisecond) < deadline do
      pause(run.poll)
      follow(run, deadline)
    else
      msg = "core did not report back before the deadline (request reload:#{run.rid} is still open on this node)"
      Logger.warning("hub run #{run.rid}: #{msg}")
      refused(msg)
    end
  end

  defp boot_topic, do: Polianka.TopicNode.Boot.config()[:id]

  # the topic store when this node holds it (a topic node), else nil: then a start that never left is only retried
  defp node_store(topic) do
    case Polianka.Config.get(:test_reload_records_store) do
      f when is_function(f, 1) ->
        f.(topic)

      _ ->
        if is_binary(topic) and Registry.lookup(Polianka.Topic.StoreRegistry, topic) != [],
          do: Polianka.Topic.Stores.via(topic)
    end
  rescue
    ArgumentError -> nil
  end

  # core's answer to a start or a resend: `{:final, result}` ends the step, `:wait` means core has it running
  defp handle({:ok, %{"ok" => true, "details" => %{"state" => "done"} = d}}, run), do: {:final, result(d, run.o)}

  defp handle({:ok, %{"ok" => false} = r}, _run) do
    text = r["text"] || "refused by core"
    if text =~ "already running", do: :wait, else: {:final, refused(text)}
  end

  defp handle(_reply, _run), do: :wait

  defp await(run), do: loop(run, System.monotonic_time(:millisecond) + run.wait)

  defp loop(run, deadline) do
    case poll(run.rid, run.tool_req) do
      {:done, d} -> result(d, run.o)
      :no_record -> resend(run, deadline)
      :pending -> continue(run, deadline)
    end
  end

  # core has no record of the run, so the start never reached it: send it again. Core starts a run only when it
  # has no record and refuses a second one while the first is registered, so this cannot run it twice.
  defp resend(run, deadline) do
    Logger.warning("hub run #{run.rid}: core has no record of it, sending the start again")

    case handle(call(run.frame, run.wait, run.tool_req), run) do
      {:final, res} -> res
      :wait -> continue(run, deadline)
    end
  end

  defp continue(run, deadline) do
    if System.monotonic_time(:millisecond) < deadline do
      pause(run.poll)
      loop(run, deadline)
    else
      msg =
        "core did not report back before the deadline (its record: var/hub-run/#{run.rid}.json on core" <>
          first_note(run) <> ")"

      Logger.warning("hub run #{run.rid}: #{msg}")
      refused(msg)
    end
  end

  defp first_note(%{first: {:error, cause}}), do: "; the start call returned {:error, #{inspect(cause)}}"
  defp first_note(_run), do: ""

  defp pause(ms) do
    receive do
    after
      ms -> :ok
    end
  end

  defp elapsed(run), do: System.monotonic_time(:millisecond) - run.began

  @doc """
  Core's verdict for the forwarded run with request id `rid`: `{:done, details}` once core has one,
  `{:gone, why}` when core has no record of it (the start never reached this core, or core lost it: nothing runs
  it there), else `:pending` (still running, or core not reachable yet). A verdict core settled because the run's
  child was gone carries `"gone" => true` and `"why"`.
  """
  def status(rid, tool_req \\ nil) do
    case poll(rid, tool_req || (&Polianka.TopicNode.Link.tool_req/2)) do
      {:done, d} -> {:done, d}
      :no_record -> {:gone, "core has no record of #{rid}"}
      _ -> :pending
    end
  end

  # core's state for the run: `{:done, details}`, `:no_record` (core never got the start), or `:pending`
  defp poll(rid, tool_req) do
    frame = %{
      "t" => "tool_req",
      "req_id" => "hub-status-" <> Polianka.EdgeLink.Ulid.generate(),
      "tool" => "_hub_run_status",
      "args" => %{"req_id" => rid}
    }

    case call(frame, @status_timeout, tool_req) do
      {:ok, %{"ok" => true, "details" => %{"state" => "done"} = d}} -> {:done, d}
      {:ok, %{"ok" => false, "text" => t}} when is_binary(t) -> if t =~ "no record", do: :no_record, else: :pending
      _ -> :pending
    end
  end

  @doc "The Runner-shaped result of a core verdict, for a run this node is following (its run step)."
  def verdict(d) do
    ok = d["ok"] == true
    ms = if is_integer(d["ms"]), do: d["ms"], else: 0

    %{
      ok: ok,
      outcome: if(ok, do: "ok", else: "failed"),
      failed_at: if(ok, do: nil, else: "run"),
      steps: [%{step: "run", ok: ok, ms: ms, note: d["line"] || "finished on core"}],
      previous_ref: nil,
      ms: ms
    }
  end

  defp call(frame, wait, tool_req) do
    tool_req.(frame, wait)
  catch
    :exit, r -> {:error, {:exit, r}}
  end

  # core's verdict (the `done` details) as the run step's exec result
  defp result(d, o) do
    ok = d["ok"] == true
    out = d["output"] || ""
    if out != "" and is_function(o[:on_output], 1), do: o.on_output.(out)
    code = if is_integer(d["exit"]), do: d["exit"], else: if(ok, do: 0, else: 1)
    %{code: code, signal: nil, stdout: out, stderr: "", timed_out: d["timed_out"] == true, error: d["error"]}
  end

  defp refused(msg), do: %{code: nil, signal: nil, stdout: "", stderr: "", timed_out: false, error: msg}
end
