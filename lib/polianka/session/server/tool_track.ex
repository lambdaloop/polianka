defmodule Polianka.Session.Server.ToolTrack do
  @moduledoc "Per-turn tool bookkeeping for a session: inputs in flight, commits, written paths, boundaries."

  require Logger
  alias Polianka.Session.Server
  alias Polianka.Session.Server.{Connect, ToolSetup}

  # Option E: a pending tool-boundary action fires once the in-flight tool calls have returned
  # (or the turn ended); a gate call while it is pending fires it too (the gate is held, see frame/3)
  @boundary_ends ~w(turn_done turn_failed turn_stopped)
  # Collect a tool call's name and input (tool_start / tool_input_delta / tool_call) for tool_done.
  @tool_in_cap 65_536

  @doc false
  # C35 (children.ts 1848): a successful bash/ipython call that ran `git commit`
  def commit_call?(%{"name" => n} = ev) when n in ["bash", "ipython"] do
    i = ev["input"]
    cmd = if is_map(i), do: i["command"] || i["code"], else: i

    ev["error"] in [nil, "", false] and ev["is_error"] != true and is_binary(cmd) and
      Regex.match?(~r/\bgit\b[^;&|\n]*\bcommit\b/, cmd)
  end

  def commit_call?(_), do: false

  @doc """
  R46 (TS children.ts:1849 / root.ts:4228): paths a successful write/edit/multiedit/apply_patch
  tool_done wrote; [] for any other or failed call.
  """
  def written_paths(%{"name" => n, "input" => i} = ev) when n in ~w(write edit multiedit) and is_map(i) do
    if ev["error"], do: [], else: Enum.filter([i["file_path"] || i["path"]], &is_binary/1)
  end

  def written_paths(%{"name" => "apply_patch", "input" => i} = ev) do
    patch =
      case i do
        m when is_map(m) -> m["patch_text"] || m["patch"] || m["input"]
        s -> s
      end

    if ev["error"] || not is_binary(patch),
      do: [],
      else:
        Regex.scan(~r/^\*\*\* (?:Add|Update) File: (.+)$|^\+\+\+ (?:b\/)?(\S+)/m, patch)
        |> Enum.map(fn m -> Enum.find(tl(m), &(&1 != "")) end)
        |> Enum.reject(&(&1 in [nil, "/dev/null"]))
        |> Enum.uniq()
  end

  def written_paths(_), do: []

  # an agent write of dev/specs/*.md re-checks the spec's build gate (Files.on_agent_file_write)
  def spec_write_hook(d, ev) do
    case Enum.filter(written_paths(ev), &String.contains?(&1, "specs/")) do
      [] ->
        :ok

      paths ->
        snap = ToolSetup.ctx_snapshot(d)
        cwd = d.cwd
        send = fn sid, text -> Server.send_message(sid, text) end

        Task.start(fn ->
          repo = Connect.topic_folder(cwd)

          if repo do
            ctx = snap |> ToolSetup.tool_ctx() |> Map.merge(%{repo: repo, send: send})
            for p <- paths, do: Polianka.Tools.Files.on_agent_file_write(ctx, p, cwd)
          end
        end)

        :ok
    end
  end

  # HEAD of the session's checkout -> its report's commits block (reports.ts noteCommit)
  def note_commit(d) do
    snap = ToolSetup.ctx_snapshot(d)
    cwd = d.cwd

    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      ctx = snap |> ToolSetup.tool_ctx() |> Map.put(:call_id, "commit:#{System.unique_integer([:positive])}")

      with true <- is_binary(cwd),
           {out, 0} <- System.cmd("git", ["-C", cwd, "log", "-1", "--format=%H%x09%s"], stderr_to_stdout: true, env: []),
           [sha | rest] <- String.split(String.trim(out), "\t"),
           true <- Regex.match?(~r/^[0-9a-f]{7,40}$/, sha) do
        Polianka.Tools.call(ctx, "report_update", %{"commit" => %{"sha" => sha, "msg" => Enum.join(rest, "\t")}})
      end
    end)
  rescue
    _ -> :ok
  end

  def boundary_check(d, %{"ev" => e} = ev) do
    gate? = e == "tool_call" and ev["name"] == "jcode_tool_gate"

    if Map.get(d, :boundary) != nil and (gate? or e in @boundary_ends or (e == "tool_done" and tools_in_flight(d) == 0)),
      do: fire_boundary(d),
      else: d
  end

  def boundary_check(d, _), do: d

  def fire_boundary(d) do
    {m, f, a} = d.boundary
    d = %{d | boundary: nil}

    try do
      apply(m, f, a)
    catch
      k, e -> Logger.warning("session #{d.id}: tool-boundary action failed: #{inspect({k, e}, limit: 10)}")
    end

    d
  end

  # tool calls started and not yet returned (the gate's own call is not one); an entry made only by
  # streamed input deltas, without a tool_start, never blocks a boundary
  def tools_in_flight(d),
    do:
      Enum.count(d.tool_in, fn {_, t} ->
        Map.get(t, :started, false) and t.name != "jcode_tool_gate" and not Map.get(t, :sdk, false)
      end)

  def note_tool(d, %{"ev" => "tool_start", "call_id" => c, "name" => n}) when is_binary(c) do
    started = %{name: n, started: true}
    %{d | tool_in: Map.update(d.tool_in, c, Map.put(started, :input, []), &Map.merge(&1, started))}
  end

  def note_tool(d, %{"ev" => "tool_input_delta", "call_id" => c, "delta" => x})
      when is_binary(c) and c != "" and is_binary(x) do
    t = Map.get(d.tool_in, c, %{name: nil, input: []})

    # past the cap the streamed input is cut and no longer valid JSON: tool_exec's assembled input replaces it
    if IO.iodata_length(t.input) > @tool_in_cap,
      do: %{d | tool_in: Map.put(d.tool_in, c, Map.put(t, :cut, true))},
      else: %{d | tool_in: Map.put(d.tool_in, c, %{t | input: [t.input, x]})}
  end

  # an SDK callback (custom tool or gate) has jcode's own call id, not the model's tool id that
  # tool_start/tool_done carry: it never gets a tool_done, so it is marked sdk and not counted in flight
  def note_tool(d, %{"ev" => "tool_call", "call_id" => c, "name" => n} = ev) when is_binary(c),
    do: %{d | tool_in: Map.put(d.tool_in, c, %{name: n, input: ev["input"], sdk: true})}

  # the assembled input of tool_exec stands in when no tool_input_delta streamed (tool_done must not blank it)
  def note_tool(d, %{"ev" => "tool_exec", "call_id" => c, "input" => %{} = i}) when is_binary(c) do
    case Map.get(d.tool_in, c) do
      %{input: []} = t -> %{d | tool_in: Map.put(d.tool_in, c, %{t | input: i})}
      %{cut: true} = t -> %{d | tool_in: Map.put(d.tool_in, c, t |> Map.delete(:cut) |> Map.put(:input, i))}
      _ -> d
    end
  end

  def note_tool(d, _), do: d

  def drop_sdk(tin, %{name: n}) when is_binary(n),
    do: Map.reject(tin, fn {_, t} -> Map.get(t, :sdk, false) and t.name == n end)

  def drop_sdk(tin, _), do: tin

  def put_tool(ev, nil), do: ev

  def put_tool(ev, %{name: n, input: i}) do
    input =
      case i do
        l when is_list(l) or is_binary(l) ->
          raw = IO.iodata_to_binary(l)

          case raw != "" && JSON.decode(raw) do
            {:ok, v} -> v
            _ -> if raw == "", do: nil, else: raw
          end

        v ->
          v
      end

    ev = if n, do: Map.put_new(ev, "name", n), else: ev
    if input == nil, do: ev, else: Map.put_new(ev, "input", input)
  end
end
