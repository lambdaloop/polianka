defmodule Polianka.Sandbox.SelfTest do
  @moduledoc """
  Launch-time sandbox self-test (access design Rule 6). A session's sandbox is probed from inside
  right after it launches: every writable path takes a file, `/dev/shm`, `/proc/self`, the private
  temp dir and (when the session may write its own git dir: commit access) the git metadata dir are
  written, and the GPU device nodes are
  checked when the host has them.

  A failure here is a hub bug, not a missing grant: it is reported to the session's manager as a
  hub bug and never to the session as "ask for access". The same probe is the end-to-end test of
  the sandbox (`test/sandbox/self_test_test.exs`, `e2e/sandbox/`).

  `checks/1`, `script/1`, `parse/1` and `message/3` are pure; `run/2` runs the probe through the
  real sandbox argv (`Polianka.Sandbox.build/2` with the probe as argv).
  """
  require Logger

  @timeout 20_000

  @doc "The checks for a built sandbox spec: `[%{name, kind, path}]`."
  def checks(spec) do
    # data_write paths are create-and-append only (Landlock --nodelete): the probe must not delete
    # there, or it fails on a sandbox that works as granted (access-v2-fix shape 4b)
    nodel = for w <- Map.get(spec.effective || %{}, :writes, []), is_map(w), w[:kind] == :data_write, do: w[:path]

    rw =
      for p <- spec.rw,
          is_binary(p),
          File.dir?(p),
          do: %{name: "write " <> p, kind: if(p in nodel, do: :append, else: :write), path: p}

    tmp = spec.effective[:tmp]
    cwd = spec.inputs[:cwd]

    base = [%{name: "/dev/shm", kind: :write, path: "/dev/shm"}, %{name: "/proc/self", kind: :proc, path: "/proc/self"}]
    tmpc = if is_binary(tmp), do: [%{name: "temp dir", kind: :write, path: tmp}], else: []
    git = if is_binary(cwd) and git_writable?(cwd, spec), do: [%{name: "git metadata", kind: :git, path: cwd}], else: []
    gpu = if File.exists?("/dev/nvidiactl"), do: [%{name: "gpu devices", kind: :gpu, path: "/dev/nvidiactl"}], else: []
    Enum.uniq_by(rw ++ base ++ tmpc ++ git ++ gpu, & &1.name)
  end

  # The git metadata probe only makes sense when the session's own git dir is writable in its
  # sandbox (commit access, or a grant on the `.git` itself). A read-only session (research) has
  # its `.git` read-only by design, so a failed write there is no hub bug and must not be probed.
  # The innermost of the writable paths and read-only overlays holding the git dir decides.
  defp git_writable?(cwd, spec) do
    case Polianka.Sandbox.git_dirs_of(cwd, Polianka.Sandbox.real_fs()) do
      [gd | _] -> bound_writable?(gd, spec)
      _ -> false
    end
  end

  # The mount that ends up on top of `path` decides, so a grant bound again over a read-only overlay
  # counts as writable. The real spec lists its binds in mount order (later ones sit on top). A spec
  # without binds (tests, legacy records) falls back to the innermost of the writable paths and
  # read-only overlays holding the path.
  defp inside?(path, dir), do: Polianka.Guard.Paths.inside?(path, dir)

  defp bound_writable?(path, %{binds: [_ | _] = binds}) do
    binds
    |> Enum.filter(fn b ->
      b[:op] in ["bind", "ro-bind"] and is_binary(b[:dst]) and inside?(path, b[:dst])
    end)
    |> List.last()
    |> case do
      %{op: "bind"} -> true
      _ -> false
    end
  end

  defp bound_writable?(path, spec) do
    rw = Enum.filter(spec.rw, &is_binary/1)
    ro = Enum.filter(Map.get(spec, :ro_overlays, []), &is_binary/1)
    inside = fn paths -> for p <- paths, inside?(path, p), do: String.length(p) end

    case {inside.(rw), inside.(ro)} do
      {[], _} -> false
      {_, []} -> true
      {w, r} -> Enum.max(w) >= Enum.max(r)
    end
  end

  @doc """
  The invariant between a session's access record and its sandbox binds: every existing folder the access grants for
  writing (`access["write"]`, `access["data_write"]`) must be writable in the built sandbox spec. `[%{name, ok: false,
  error}]` for each one that is not (an ancestor bound read-only, a dropped own folder), empty when the binds match.
  """
  def bind_gaps(inp, spec) do
    acc = Map.new(inp[:access] || %{}, fn {k, v} -> {to_string(k), v} end)

    for p <- List.wrap(acc["write"]) ++ List.wrap(acc["data_write"]),
        is_binary(p),
        p = String.replace(p, ~r{/\*\*?$}, ""),
        Path.type(p) == :absolute,
        File.dir?(p),
        real = Polianka.Sandbox.realpath_loose(p, Polianka.Sandbox.real_fs()),
        not bound_writable?(real, spec),
        do: %{
          name: "bind " <> p,
          ok: false,
          error: "the access record grants write here but the sandbox does not bind it writable"
        }
  end

  @doc "The sh script that runs `checks`; prints `ok <name>` or `fail <name>: <reason>` per check."
  def script(checks) do
    Enum.map_join(checks, "\n", fn c ->
      name = sh(c.name)

      body =
        case c.kind do
          :write ->
            "f=#{sh(c.path)}/.polianka-probe-$$; : > \"$f\" && rm -f \"$f\""

          # one stable probe file, appended to: needs no delete right, never piles up
          :append ->
            "f=#{sh(c.path)}/.polianka-probe; : >> \"$f\""

          :proc ->
            "echo probe > /proc/self/comm"

          :git ->
            "d=$(git -C #{sh(c.path)} rev-parse --absolute-git-dir) && : > \"$d/polianka-probe\" && rm -f \"$d/polianka-probe\""

          :gpu ->
            "test -r #{sh(c.path)} && test -w #{sh(c.path)}"
        end

      "if err=$( { #{body}; } 2>&1 ); then echo ok #{name}; else echo \"fail #{String.replace(name, "'", "")}: $err\" | tr '\\n' ' '; echo; fi"
    end)
  end

  defp sh(s), do: "'" <> String.replace(to_string(s), "'", "'\\''") <> "'"

  @doc "`[%{name, ok, error}]` from the probe's output."
  def parse(out) do
    for line <- String.split(to_string(out), "\n", trim: true) do
      case line do
        "ok " <> name ->
          %{name: name |> String.trim("'"), ok: true, error: nil}

        "fail " <> rest ->
          {name, err} =
            case String.split(rest, ": ", parts: 2) do
              [n, e] -> {n, e}
              [n] -> {n, ""}
            end

          %{name: String.trim(name, "'"), ok: false, error: String.trim(err)}

        _ ->
          %{name: line, ok: false, error: "unexpected probe output"}
      end
    end
  end

  @doc "The manager line for failed results, or nil when all passed."
  def message(results, session_name, profile \\ nil) do
    case Enum.reject(results, & &1.ok) do
      [] ->
        nil

      bad ->
        list = Enum.map_join(bad, "; ", &"#{&1.name} (#{&1.error})")

        "[polianka sandbox self-test] #{session_name || "a session"}'s sandbox#{profile && " (#{profile})"} failed its launch probe: #{list}. " <>
          "This is a hub bug, not a missing grant: do not tell the session to request access for it."
    end
  end

  @doc """
  Probe a sandbox input (`Polianka.Sandbox.build/2` input without `:argv`). `{:ok, results}` or
  `{:error, reason}` when the probe itself could not run.
  """
  def run(inp, fs \\ nil) do
    inp = Map.new(inp)

    base =
      if fs,
        do: Polianka.Sandbox.build(Map.put(inp, :argv, []), fs),
        else: Polianka.Sandbox.build(Map.put(inp, :argv, []))

    probe = ["sh", "-c", script(checks(base))]

    spec =
      Map.put(inp, :argv, probe) |> then(&if fs, do: Polianka.Sandbox.build(&1, fs), else: Polianka.Sandbox.build(&1))

    [exe | args] = spec.argv

    task = Task.async(fn -> System.cmd(exe, args, stderr_to_stdout: true, env: []) end)

    case Task.yield(task, @timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {out, 0}} -> {:ok, parse(out) ++ bind_gaps(inp, base)}
      {:ok, {out, code}} -> {:error, "probe exited #{code}: #{String.slice(out, 0, 300)}"}
      _ -> {:error, "probe timed out"}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc """
  Probe and report: a failure goes to the session's manager (`config :polianka,
  :test_selftest_notify`, an MFA called with `[session_id, text]` appended; default
  `Polianka.Edge.Runtime.HostDeps.manager_line/2`) and the log. Never raises.
  """
  def run_and_report(inp, fs \\ nil) do
    case run(inp, fs) do
      {:ok, results} ->
        case message(results, inp[:name] || inp[:session], inp[:profile]) do
          nil ->
            :ok

          text ->
            notify(inp[:session], text)
            {:failed, results}
        end

      {:error, why} ->
        Logger.warning("sandbox self-test #{inp[:session]}: could not run: #{why}")
        {:error, why}
    end
  catch
    _, e -> {:error, inspect(e)}
  end

  defp notify(sid, text) do
    Logger.error("sandbox self-test #{sid}: #{text}")

    with {m, f, a} <- Polianka.Config.get(:test_selftest_notify),
         true <- is_binary(sid) do
      apply(m, f, a ++ [sid, text])
    end
  catch
    _, _ -> :ok
  end
end
