defmodule Polianka.Actions.HubRelease do
  @moduledoc """
  A declared action that runs the hub's release (`hot-reload-polianka-elixir`, `restart-polianka-elixir`,
  `deploy`) inside a topic sandbox (POLIANKA_ROLE=topic: no node name, no cookie) runs its run step on core
  instead. The step is forwarded as `_hub_run` over the topic's edge link, and core runs its own fixed script
  (`Polianka.EdgeLink.HubRun`) with its node name and cookie. The cookie never leaves core.

  Core keeps a durable verdict per request id. A forwarded run whose reply was lost (the link dropped, or core
  restarted with the release) waits for that verdict (`_hub_run_status`) instead of being reported as failed.
  A topic that restarted mid-run asks for it the same way (`status/2`, used by `Polianka.Actions.Runs`).

  Only the run step of those three names is forwarded. Health checks, other actions, and every process
  outside a topic sandbox run locally, as before.
  """

  alias Polianka.Actions.Decl

  @names ~w(hot-reload-polianka-elixir restart-polianka-elixir deploy)
  # the longest a forwarded run is waited for: core's timeout plus a minute
  @wait_ms %{
    "hot-reload-polianka-elixir" => 960_000,
    "restart-polianka-elixir" => 360_000,
    "deploy" => 1_860_000
  }
  @poll_ms 5_000
  @status_timeout 30_000

  @doc "Whether a run of `name` in this node is forwarded to core: a topic sandbox and one of the three names."
  def forwarded?(name), do: topic_sandbox?() and name in @names

  @doc "How long a forwarded run of `name` is waited for, in ms."
  def wait_ms(name), do: Map.get(@wait_ms, name, 960_000)

  @doc "The request id a forwarded run `run` (its run id) is known by on core."
  def request_id(run), do: "hub-run-" <> String.replace(to_string(run), ~r/[^A-Za-z0-9_-]/, "")

  @doc """
  The `exec` for `Polianka.Actions.Runner` (`base` is the normal exec). Opts: `:run` (the run id: the request
  id is then `request_id/1` of it, so a restarted topic can ask for the verdict), `:tool_req`
  (`(frame, timeout) -> {:ok, res} | {:error, term}`, default `Polianka.EdgeLink.Client.tool_req/2`),
  `:wait_ms` and `:poll_ms` (tests).
  """
  def exec_for(decl, values, base, opts \\ []) do
    tool_req = opts[:tool_req] || (&Polianka.EdgeLink.Client.tool_req/2)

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
    args =
      if is_binary(values["sha"]),
        do: %{"action" => decl.name, "sha" => values["sha"]},
        else: %{"action" => decl.name}

    rid = if is_binary(opts[:run]), do: request_id(opts[:run]), else: "hub-run-" <> Polianka.EdgeLink.Ulid.generate()
    frame = %{"t" => "tool_req", "req_id" => rid, "tool" => "_hub_run", "args" => args}
    wait = opts[:wait_ms] || wait_ms(decl.name)

    case call(frame, wait, tool_req) do
      {:ok, %{"ok" => true, "details" => %{"state" => "done"} = d}} -> result(d, o)
      {:ok, %{"ok" => false} = r} -> refused(r["text"] || "refused by core")
      # no reply, or core is still running it (or restarting it): wait for its verdict
      _ -> await(rid, wait, o, opts, tool_req)
    end
  end

  defp await(rid, wait, o, opts, tool_req) do
    poll = opts[:poll_ms] || @poll_ms
    loop(rid, System.monotonic_time(:millisecond) + wait, poll, o, tool_req)
  end

  defp loop(rid, deadline, poll, o, tool_req) do
    case status(rid, tool_req) do
      {:done, d} ->
        result(d, o)

      :pending ->
        if System.monotonic_time(:millisecond) < deadline do
          # a timed wait between polls; the deadline above bounds the loop
          receive do
          after
            poll -> :ok
          end

          loop(rid, deadline, poll, o, tool_req)
        else
          refused("core did not report back before the deadline (its record: var/hub-run/#{rid}.json on core)")
        end
    end
  end

  @doc """
  Core's verdict for the forwarded run with request id `rid`: `{:done, details}` once core has one, else
  `:pending` (still running or restarting, unknown to core so far, or core not reachable yet).
  """
  def status(rid, tool_req \\ nil) do
    tool_req = tool_req || (&Polianka.EdgeLink.Client.tool_req/2)

    frame = %{
      "t" => "tool_req",
      "req_id" => "hub-status-" <> Polianka.EdgeLink.Ulid.generate(),
      "tool" => "_hub_run_status",
      "args" => %{"req_id" => rid}
    }

    case call(frame, @status_timeout, tool_req) do
      {:ok, %{"ok" => true, "details" => %{"state" => "done"} = d}} -> {:done, d}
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
