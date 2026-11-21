defmodule Polianka.Jcode.Daemon do
  @moduledoc """
  Starts a private jcode daemon detached from this node (setsid, own process
  group, pid file), so a node restart never kills it. Reuses a live one.
  """
  require Logger

  def paths(run), do: %{api: Path.join(run, "jcode-api.sock"), main: Path.join(run, "jcode.sock"), pid: Path.join(run, "bridge.pid"), log: Path.join(run, "bridge.log")}

  def alive?(run) do
    case :gen_tcp.connect({:local, paths(run).api}, 0, [:binary, active: false], 1000) do
      {:ok, s} -> :gen_tcp.close(s); true
      _ -> false
    end
  end

  def ensure(opts) do
    run = opts[:run]
    if alive?(run), do: {:ok, :reused}, else: launch(opts)
  end

  def launch(opts) do
    run = opts[:run]
    p = paths(run)
    File.mkdir_p!(run)
    # A server left from an earlier bridge would hold the main socket's lock
    # while we delete its socket file: stop every process of this run first.
    kill_procs(run, "KILL")
    for f <- [p.api, p.main, p.pid], do: File.rm(f)
    bin = opts[:jcode_bin] || System.find_executable("jcode")
    env = [
      {"JCODE_HOME", opts[:home]},
      {"JCODE_RUNTIME_DIR", run},
      {"JCODE_API_SOCKET", p.api},
      {"JCODE_SOCKET", p.main},
      {"JCODE_NO_AUTO_UPDATE", "1"},
      {"JCODE_TEST_SESSION", "1"},
      # Background-task completions come back as wake_requested events and the
      # session delivers them itself (it also works across node restarts).
      {"JCODE_WAKE_MODE", "external"}
    ]
    envs = Enum.map_join(env, " ", fn {k, v} -> "#{k}=#{shq(v)}" end)
    cmd = "cd #{shq(opts[:cwd] || run)} && #{envs} setsid -f sh -c 'echo $$ > #{p.pid}; exec #{shq(bin)} --no-update api-bridge --api-socket #{p.api}' >> #{shq(p.log)} 2>&1 < /dev/null"
    {_, 0} = System.cmd("sh", ["-c", cmd])
    wait(run, System.monotonic_time(:millisecond) + 30_000, p.pid)
  end

  defp wait(run, deadline, pidfile) do
    cond do
      alive?(run) -> {:ok, :launched}
      System.monotonic_time(:millisecond) > deadline -> {:error, :daemon_start_timeout}
      exited?(pidfile) -> {:error, :daemon_exited}
      true -> Process.sleep(100); wait(run, deadline, pidfile)
    end
  end

  defp exited?(pidfile) do
    case File.read(pidfile) do
      {:ok, pid} -> not File.exists?("/proc/#{String.trim(pid)}")
      _ -> false
    end
  end

  def kill(run, sig \\ "KILL"), do: kill_procs(run, sig)

  # The bridge and the server it starts both carry JCODE_RUNTIME_DIR=run in
  # their environment; the server is not in the bridge's process group.
  def procs(run) do
    want = "JCODE_RUNTIME_DIR=" <> run
    for pid <- File.ls!("/proc"), String.match?(pid, ~r/^\d+$/),
        {:ok, env} <- [File.read("/proc/#{pid}/environ")],
        want in String.split(env, <<0>>), do: pid
  end

  def kill_procs(run, sig) do
    case procs(run) do
      [] -> :ok
      pids -> System.cmd("kill", ["-#{sig}" | pids], stderr_to_stdout: true); :ok
    end
  end

  defp shq(s), do: "'" <> String.replace(to_string(s), "'", "'\\''") <> "'"
end
