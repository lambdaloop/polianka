defmodule Polianka.Jcode.Daemon do
  @moduledoc """
  Starts a private jcode daemon detached from this node (setsid, own process
  group, pid file), so a node restart never kills it. Reuses a live one.
  """
  require Logger

  def paths(run), do: %{api: Path.join(run, "jcode-api.sock"), main: Path.join(run, "jcode.sock"), pid: Path.join(run, "bridge.pid"), log: Path.join(run, "bridge.log")}

  @doc """
  One probe of the API socket: `:up`, `:down` (no socket file, or nobody
  listening: safe to relaunch) or `:unknown` (slow or other error: the daemon
  may be busy, never kill it on this).
  """
  def probe(run, timeout \\ 1000) do
    case :gen_tcp.connect({:local, paths(run).api}, 0, [:binary, active: false], timeout) do
      {:ok, s} -> :gen_tcp.close(s); :up
      {:error, e} when e in [:enoent, :econnrefused] -> :down
      {:error, _} -> :unknown
    end
  end

  def alive?(run), do: probe(run) == :up

  @doc """
  Reuse a live daemon or launch one. A daemon is relaunched only when it is
  provably gone (socket missing or refused, or its bridge pid no longer runs
  with the recorded start time); a slow probe is retried for about 5 s and then
  reported as `{:error, :daemon_unresponsive}` without killing anything.
  Serialized per run dir so two callers never launch twice.
  """
  def ensure(opts) do
    run = opts[:run]
    :global.trans({{__MODULE__, run}, self()}, fn -> ensure_locked(opts) end, [node()], 0) || {:error, :locked}
  end

  defp ensure_locked(opts, tries \\ 3) do
    run = opts[:run]
    case probe(run, opts[:probe_ms] || 1000) do
      :up -> {:ok, :reused}
      :down -> launch(opts)
      :unknown ->
        cond do
          not bridge_running?(run) -> launch(opts)
          tries > 1 -> Process.sleep(opts[:retry_ms] || 1500); ensure_locked(opts, tries - 1)
          true -> {:error, :daemon_unresponsive}
        end
    end
  end

  @doc "True when the recorded bridge pid still runs and is the same process (start time matches)."
  def bridge_running?(run) do
    with {:ok, txt} <- File.read(paths(run).pid),
         [pid | rest] <- String.split(String.trim(txt)),
         {:ok, st} <- start_time(pid) do
      rest == [] or rest == [st]
    else
      _ -> false
    end
  end

  def start_time(pid) do
    with {:ok, stat} <- File.read("/proc/#{pid}/stat"),
         [_, after_comm] <- :binary.split(stat, ")", [:trim]) |> rsplit(stat),
         st when is_binary(st) <- after_comm |> String.split() |> Enum.at(19) do
      {:ok, st}
    else
      _ -> :error
    end
  end

  # the command name may itself contain ")": split at the last one
  defp rsplit(_, stat) do
    case :binary.matches(stat, ")") do
      [] -> :error
      ms -> {pos, 1} = List.last(ms); [binary_part(stat, 0, pos), binary_part(stat, pos + 1, byte_size(stat) - pos - 1)]
    end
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
    res = wait(run, System.monotonic_time(:millisecond) + 30_000, p.pid)
    with {:ok, _} <- res, {:ok, txt} <- File.read(p.pid), [pid] <- String.split(String.trim(txt)),
         {:ok, st} <- start_time(pid) do
      File.write(p.pid <> ".tmp", "#{pid} #{st}\n")
      File.rename(p.pid <> ".tmp", p.pid)
    end
    res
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
      {:ok, txt} -> not File.exists?("/proc/#{txt |> String.split() |> List.first()}")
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
