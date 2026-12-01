defmodule Polianka.Jobs.Sources do
  @moduledoc "File readers for jcode state (jcode-map.ts readLoadedSessions / readBgStatusFiles / swarm snapshots / tails)."

  @doc """
  Loaded session ids from `<jcode_home>/active_pids/<sid>` (file holds a pid); nil if unknown. A
  sandboxed daemon records pids of its own pid namespace, which mean nothing on the host: when files
  exist but none names a live process of this jcode home, the answer is unknown (nil), never "none
  loaded" (that retired every swarm member of a sandboxed session as "no longer loaded").
  """
  def loaded_sessions(jcode_home, alive? \\ nil) do
    alive? = alive? || (&home_pid_alive?(jcode_home, &1))
    dir = Path.join(jcode_home, "active_pids")

    case File.ls(dir) do
      {:ok, names} ->
        live =
          Enum.filter(names, fn sid ->
            case File.read(Path.join(dir, sid)) do
              {:ok, s} ->
                case Integer.parse(String.trim(s)) do
                  {pid, _} -> alive?.(pid)
                  _ -> false
                end

              _ ->
                false
            end
          end)

        if names != [] and live == [], do: nil, else: MapSet.new(live)

      {:error, :enoent} ->
        MapSet.new()

      _ ->
        nil
    end
  end

  @doc """
  The liveness check for pids named in bg status files. `loaded` is `loaded_sessions/1`: nil means the jcode
  home's own pids are not visible on the host (a sandboxed daemon in its own pid namespace), so a bg task's pid
  cannot be judged either: everything counts as alive and only the status file decides (never "lost").
  """
  def bg_pid_alive(nil), do: fn _ -> true end
  def bg_pid_alive(_loaded), do: &pid_alive?/1

  @doc "Decoded `<tmpdir>/jcode-bg-tasks/*.status.json` for `session_id` (one id or a list; all when nil). `{:ok, list} | :error`."
  def bg_status_files(tmpdir, session_id) do
    dir = Path.join(tmpdir, "jcode-bg-tasks")

    case File.ls(dir) do
      {:ok, names} ->
        files =
          for n <- names,
              String.ends_with?(n, ".status.json"),
              {:ok, s} <- [File.read(Path.join(dir, n))],
              {:ok, %{} = m} <- [JSON.decode(s)],
              session_id == nil or m["session_id"] in List.wrap(session_id),
              do: m

        {:ok, files}

      {:error, :enoent} ->
        {:ok, []}

      _ ->
        :error
    end
  end

  @doc "Last non-empty line of `<tmpdir>/jcode-bg-tasks/<id>.output`, or nil."
  def tail_line(tmpdir, id) do
    if Regex.match?(~r/^[A-Za-z0-9_-]{1,64}$/, id) do
      Polianka.Watches.Core.read_log_tail(Path.join([tmpdir, "jcode-bg-tasks", id <> ".output"]), 4096)
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> List.last()
    end
  end

  @doc """
  Members of every swarm snapshot (`<state>/swarm/*.json`). A session listed by several
  snapshots comes from the newest one (by updated_at_unix_ms), so members of an older
  swarm are not taken for vanished ones.
  """
  def swarm_members(jcode_home, env \\ System.get_env()) do
    dir = if d = env["JCODE_STATE_DIR"], do: Path.join(d, "swarm"), else: Path.join([jcode_home, "state", "swarm"])

    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.ends_with?(&1, ".json"))
        |> Enum.flat_map(fn n ->
          with {:ok, s} <- File.read(Path.join(dir, n)), {:ok, %{} = m} <- JSON.decode(s), do: [m], else: (_ -> [])
        end)
        |> Enum.sort_by(&(&1["updated_at_unix_ms"] || 0), :desc)
        |> Enum.flat_map(&List.wrap(&1["members"]))
        |> Enum.filter(&is_map/1)
        |> Enum.uniq_by(& &1["session_id"])

      _ ->
        []
    end
  end

  def pid_alive?(pid) when is_integer(pid) and pid > 0, do: File.exists?("/proc/#{pid}")
  def pid_alive?(_), do: false

  @doc """
  A live host process whose environment has JCODE_HOME=<home>. An environ we may not read (EACCES) is
  another user's process (a kernel thread or a foreign daemon that reuses a sandbox pid number), never this
  home's jcode. Any other read error trusts the pid.
  """
  def home_pid_alive?(home, pid) when is_integer(pid) and pid > 0 do
    case File.read("/proc/#{pid}/environ") do
      {:ok, env} ->
        String.contains?(env, "JCODE_HOME=" <> home <> <<0>>) or String.ends_with?(env, "JCODE_HOME=" <> home)

      {:error, reason} when reason in [:enoent, :eacces, :eperm] ->
        false

      _ ->
        pid_alive?(pid)
    end
  end

  def home_pid_alive?(_, _), do: false
end
