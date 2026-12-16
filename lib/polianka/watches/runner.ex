defmodule Polianka.Watches.Runner do
  @moduledoc """
  Runs one watch check (ext/src/watch/runner.ts): `bash -lc` under MuonTrap with a hard timeout (the whole process
  tree dies with it), under the bwrap `check` profile when the sandbox is on. stdout and stderr come back merged in
  `stdout` (MuonTrap has one pipe); a timeout is reported in `stderr` like TS.
  """

  @cap 64 * 1024

  @doc """
  bwrap argv running `cmd` inside the owning session's sandbox (`Polianka.Sandbox.build/2` on its
  `Polianka.Sandbox.Session.input/1`): the same binds and masks as its daemon, network unshared unless
  the session has network access, `--die-with-parent` so the GNU-timeout group kill takes the whole
  pid namespace down, bwrap's no-new-privs, started in `cwd`. `{:ok, argv}` or `{:error, why}`.
  """
  def sandbox_argv(inp, cmd, cwd, fs \\ Polianka.Sandbox.real_fs()) do
    inp = Map.new(inp)
    acc = Map.new(inp[:access] || %{}, fn {k, v} -> {to_string(k), v} end)
    net_args = if acc["network"] in [false, "off"], do: ["--unshare-net"]

    inp =
      inp
      |> Map.drop([:prelude, :net_env])
      |> Map.merge(%{net_args: net_args, new_session: true, argv: ["bash", "-lc", cmd]})

    spec = Polianka.Sandbox.build(inp, fs)
    for d <- spec.mkdir, do: File.mkdir_p(d)
    [bw | rest] = spec.argv
    {pre, post} = Enum.split_while(rest, &(&1 != "--"))
    dir = if is_binary(cwd) and cwd != "", do: Polianka.Sandbox.realpath_loose(cwd, fs), else: spec.inputs.cwd
    pre = chdir(pre, dir)
    {:ok, [bw, "--die-with-parent" | pre] ++ post}
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp chdir(["--chdir", _ | rest], dir), do: ["--chdir", dir | rest]
  defp chdir([a | rest], dir), do: [a | chdir(rest, dir)]
  defp chdir([], dir), do: ["--chdir", dir]

  def check_argv(cmd, cwd, opts) do
    if argv = opts[:argv] do
      argv
    else
      check_argv1(cmd, cwd, opts)
    end
  end

  defp check_argv1(cmd, cwd, opts) do
    if not Keyword.get(opts, :sandbox, false) do
      ["bash", "-lc", cmd]
    else
      real = &real_path/1
      rcwd = real.(cwd) || cwd
      argv = bwrap_base(opts)
      argv = if rcwd == "/tmp" or String.starts_with?(rcwd, "/tmp/"), do: argv, else: argv ++ ["--tmpfs", "/tmp"]
      argv = if c = opts[:config_dir] && real.(opts[:config_dir]), do: argv ++ ["--tmpfs", c], else: argv

      argv ++
        [
          "--unshare-user",
          "--unshare-pid",
          "--share-net",
          "--die-with-parent",
          "--chdir",
          rcwd,
          "--",
          "bash",
          "-lc",
          cmd
        ]
    end
  end

  defp real_path(p) do
    case :file.read_link_all(p) do
      {:ok, r} -> to_string(r)
      _ -> if File.exists?(p), do: Path.expand(p), else: nil
    end
  end

  defp bwrap_base(opts) do
    [
      Keyword.get(opts, :bwrap, "bwrap"),
      "--ro-bind",
      "/",
      "/",
      "--dev-bind",
      "/dev",
      "/dev",
      "--tmpfs",
      "/dev/shm",
      "--proc",
      "/proc"
    ]
  end

  @doc "Returns `%{exit, stdout, stderr, ms, error}`. Never raises."
  def run(cmd, cwd, timeout_ms, env, opts \\ []) do
    if missing_cwd?(cwd),
      do: %{
        exit: nil,
        stdout: "",
        stderr: "working dir does not exist: #{cwd}, so the check did not run\n",
        ms: 0,
        error: true
      },
      else: run_check(cmd, cwd, timeout_ms, env, opts)
  end

  # A named working dir that is gone fails the check with its path: it must not run from HOME instead.
  defp missing_cwd?(cwd), do: is_binary(cwd) and cwd != "" and not File.dir?(cwd)

  defp run_check(cmd, cwd, timeout_ms, env, opts) do
    # GNU timeout puts the check in its own process group and SIGKILLs the whole group at the deadline, so
    # backgrounded children (`a & b`) die too; MuonTrap's own (later) timeout is the backstop.
    secs = :erlang.float_to_binary(max(1, timeout_ms) / 1000, decimals: 3)
    [exe | args] = [Keyword.get(opts, :timeout_bin, "timeout"), "-s", "KILL", secs | check_argv(cmd, cwd, opts)]
    t0 = System.monotonic_time(:millisecond)
    dir = if is_binary(cwd) and File.dir?(cwd), do: cwd, else: System.user_home!()
    res = spawn_check(exe, args, dir, env, timeout_ms)
    result(res, System.monotonic_time(:millisecond) - t0, timeout_ms)
  end

  defp spawn_check(exe, args, dir, env, timeout_ms) do
    MuonTrap.cmd(exe, args,
      cd: dir,
      env: Enum.map(env, fn {k, v} -> {to_string(k), to_string(v)} end),
      stderr_to_stdout: true,
      timeout: max(1, round(timeout_ms)) + 2_000
    )
  rescue
    e -> {:spawn_error, spawn_error_text(Exception.message(e), exe, dir)}
  end

  defp result({:spawn_error, msg}, ms, _timeout_ms), do: %{exit: nil, stdout: "", stderr: msg, ms: ms, error: true}

  defp result({out, :timeout}, ms, timeout_ms), do: timed_out(out, ms, timeout_ms)

  defp result({out, 137}, ms, timeout_ms) when ms >= timeout_ms, do: timed_out(out, ms, timeout_ms)

  defp result({out, code}, ms, _timeout_ms) when is_integer(code),
    do: %{exit: code, stdout: tail(out), stderr: "", ms: ms, error: code in [126, 127, 255]}

  defp timed_out(out, ms, timeout_ms),
    do: %{exit: nil, stdout: tail(out), stderr: "timeout after #{round(timeout_ms)} ms\n", ms: ms, error: true}

  @doc false
  # The text a failed spawn leaves in the check's stderr, naming the program and the working dir. MuonTrap raises a bare
  # :enoent both when the program is missing from PATH and when its own port binary (under the node's boot release)
  # is gone because the release dir was pruned: the second case only a node restart fixes, so it is checked and named.
  def spawn_error_text(msg, exe, dir, muontrap_bin \\ muontrap_bin()) do
    if String.contains?(msg, "enoent") do
      hint =
        cond do
          String.contains?(msg, "muontrap") -> " (MuonTrap is gone: its release dir was pruned, restart the node)"
          not File.exists?(muontrap_bin) -> " (MuonTrap is gone: #{muontrap_bin} is missing, restart the node)"
          true -> ""
        end

      "watch check could not start: #{msg}; program #{exe}, working dir #{dir}#{hint}"
    else
      msg
    end
  end

  defp muontrap_bin, do: Application.app_dir(:muontrap, ["priv", "muontrap"])

  defp tail(out) do
    out = if String.valid?(out), do: out, else: :unicode.characters_to_binary(out, :latin1)
    if byte_size(out) > @cap, do: binary_part(out, byte_size(out) - @cap, @cap), else: out
  end
end
