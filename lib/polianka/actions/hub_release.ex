defmodule Polianka.Actions.HubRelease do
  @moduledoc """
  A declared action that runs the hub's release (`hot-reload-polianka-elixir`, `restart-polianka-elixir`,
  `deploy`) inside a topic sandbox (POLIANKA_ROLE=topic: no node name, no cookie) runs its run step on core
  instead. The step is forwarded as `_hub_run` over the topic's edge link, and core runs its own fixed script
  (`Polianka.EdgeLink.HubRun`) with its node name and cookie. The cookie never leaves core.

  Only the run step of those three names is forwarded. Health checks, other actions, and every process
  outside a topic sandbox run locally, as before.
  """

  alias Polianka.Actions.Decl

  @names ~w(hot-reload-polianka-elixir restart-polianka-elixir deploy)

  @doc """
  The `exec` for `Polianka.Actions.Runner` (`base` is the normal exec). Opts (tests): `:tool_req`
  (`(frame, timeout) -> {:ok, res} | {:error, term}`, default `Polianka.EdgeLink.Client.tool_req/2`).
  """
  def exec_for(decl, values, base, opts \\ []) do
    tool_req = opts[:tool_req] || (&Polianka.EdgeLink.Client.tool_req/2)

    fn argv, o ->
      if forward?(decl, values, argv) do
        forward(decl, values, o, tool_req)
      else
        base.(argv, o)
      end
    end
  end

  defp forward?(decl, values, argv) do
    topic_sandbox?() and decl.name in @names and argv == Decl.build_argv(decl.run, values)
  end

  defp topic_sandbox?, do: System.get_env("POLIANKA_ROLE") == "topic"

  defp forward(decl, values, o, tool_req) do
    args =
      if is_binary(values["sha"]), do: %{"action" => decl.name, "sha" => values["sha"]}, else: %{"action" => decl.name}

    frame = %{
      "t" => "tool_req",
      "req_id" => "hub-run-" <> Polianka.EdgeLink.Ulid.generate(),
      "tool" => "_hub_run",
      "args" => args
    }

    res =
      try do
        tool_req.(frame, o.timeout_ms + 60_000)
      catch
        :exit, r -> {:error, {:exit, r}}
      end

    result(res, o)
  end

  # core answers ok with the script's result in details; a refusal comes back as ok false with text
  defp result({:ok, %{"ok" => true, "details" => %{} = d}}, o) do
    out = d["output"] || ""
    if out != "" and is_function(o[:on_output], 1), do: o.on_output.(out)
    %{code: d["exit"], signal: nil, stdout: out, stderr: "", timed_out: d["timed_out"] == true, error: d["error"]}
  end

  defp result({:ok, %{} = r}, _o), do: refused(r["text"] || "refused by core")
  defp result({:error, :no_link}, _o), do: refused("no edge link to core")
  defp result({:error, reason}, _o), do: refused("core link: #{inspect(reason)}")
  defp result(other, _o), do: refused("core answered: #{inspect(other, limit: 5)}")

  defp refused(msg), do: %{code: nil, signal: nil, stdout: "", stderr: "", timed_out: false, error: msg}
end
