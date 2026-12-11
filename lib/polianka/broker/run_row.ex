defmodule Polianka.Broker.RunRow do
  @moduledoc """
  The Jobs row of one `hub_run_approved` request. Pure: `payload/2` turns a broker record into the
  `subagent.updated` payload the jobs read model shows as a "command" row, from the moment the request
  is made until it ends. Rows are keyed `run:<request id>`; the broker publishes one on every state change.

  A detached launch (`setsid nohup … &`) ends when its launcher exits, so it is labelled "launched", not
  "running": its own process is not watched.
  """

  alias Polianka.Broker.Creds

  @max_label 60
  @cd ~r/^cd\s+("[^"]*"|'[^']*'|\S+)\s*(&&|;)\s*/
  @env ~r/^[A-Za-z_][A-Za-z0-9_]*=\S*\s+/
  @detach ~r/\b(nohup|setsid)\b/
  @background ~r/(^|[^&>|0-9])&(\s|\z)/

  @doc "The Jobs row payload of a broker record at time `at` (ISO), or nil when it has no id or session."
  def payload(rec, at) do
    case {rec["id"], rec["session"]} do
      {id, sid} when is_binary(id) and is_binary(sid) and sid != "" ->
        detached = detached?(raw_command(rec))
        {status, last_line} = outcome(rec["state"], rec, detached)
        ended = if status == "done", do: rec["finished_at"] || rec["settled_at"] || at

        base = %{
          session: sid,
          node: sid,
          id: "run:" <> id,
          kind: "run",
          name: label(rec),
          status: status,
          last_line: last_line,
          started_at: rec["created_at"] || at,
          ended_at: ended,
          deleted: false,
          at: at
        }

        case rec["topic"] do
          topic when is_binary(topic) -> Map.put(base, :topic, topic)
          _ -> base
        end

      _ ->
        nil
    end
  end

  @doc "Publishes the request's Jobs row through the broker's event sink `emit`: one update per state change."
  def emit(rec, emit, at) do
    case payload(rec, at) do
      nil -> :ok
      payload -> emit.("subagent.updated", payload)
    end
  end

  @doc "Short label of a request: the shell command with cd and env noise stripped, one line, at most 60 characters."
  def label(rec) do
    rec
    |> raw_command()
    |> strip_noise()
    |> redact()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> clip()
  end

  @doc "True when a shell command starts a process with nohup or setsid and ends by backgrounding it with a lone `&`."
  def detached?(cmd) when is_binary(cmd),
    do: Regex.match?(@detach, cmd) and Regex.match?(@background, cmd)

  def detached?(_cmd), do: false

  # the unredacted command as a shell line: the argv of `sh -c <cmd>` unwrapped, anything else joined.
  # Only used for the detached check and, once noise is stripped, passed through `redact/1` before display.
  # Joined here, not by Polianka.Broker.shell_join/1, which would make a dependency cycle with the broker.
  defp raw_command(rec) do
    argv = rec |> Map.get("argv") |> List.wrap()

    case argv do
      [sh, "-c", cmd] when sh in ["sh", "bash"] and is_binary(cmd) -> cmd
      _ -> Enum.map_join(argv, " ", &quote_arg/1)
    end
  end

  defp quote_arg(a) do
    if a =~ ~r/^[A-Za-z0-9_@%+=:,.\/-]+$/,
      do: a,
      else: "'" <> String.replace(a, "'", ~S('"'"')) <> "'"
  end

  # Creds.redact_argv/1 rewrites shell text (it collapses "&&" and drops a trailing "&"), so it runs last, on
  # the already-stripped label only.
  defp redact(s) do
    case Creds.redact_argv([s]) do
      [out] when is_binary(out) -> out
      _ -> s
    end
  end

  defp strip_noise(s) do
    t = s |> strip_once(@cd) |> strip_once(@env)
    if t == s, do: s, else: strip_noise(t)
  end

  defp strip_once(s, re), do: Regex.replace(re, s, "", global: false)

  defp clip(""), do: "command"

  defp clip(s) do
    if String.length(s) > @max_label,
      do: String.slice(s, 0, @max_label - 1) <> "…",
      else: s
  end

  # {status, last line} of a request in a given broker state
  defp outcome("asked", _rec, _detached), do: {"running", "waiting for approval"}
  defp outcome("started", _rec, true), do: {"running", "launching"}
  defp outcome("started", _rec, false), do: {"running", "running"}
  defp outcome("denied", _rec, _detached), do: {"done", "denied"}
  defp outcome("unknown", _rec, _detached), do: {"done", "failed, lost on restart"}
  defp outcome("failed", _rec, _detached), do: {"done", "failed, not run"}

  defp outcome("done", rec, detached) do
    case exit_of(rec) do
      0 when detached -> {"done", "launched"}
      0 -> {"done", "done exit 0"}
      n when is_integer(n) -> {"done", "failed exit #{n}"}
      _ -> {"done", "failed"}
    end
  end

  defp outcome(_state, _rec, _detached), do: {"running", "queued"}

  defp exit_of(rec) do
    case rec["result"] do
      %{} = r -> Map.get(r, "exit", Map.get(r, :exit))
      _ -> nil
    end
  end
end
