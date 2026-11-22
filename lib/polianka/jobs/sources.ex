defmodule Polianka.Jobs.Sources do
  @moduledoc "File readers for jcode state (jcode-map.ts readLoadedSessions / readBgStatusFiles / swarm snapshots / tails)."

  @doc "Loaded session ids from `<jcode_home>/active_pids/<sid>` (file holds a pid); nil if the dir is unreadable."
  def loaded_sessions(jcode_home, alive? \\ &pid_alive?/1) do
    dir = Path.join(jcode_home, "active_pids")

    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(fn sid ->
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
        |> MapSet.new()

      {:error, :enoent} ->
        MapSet.new()

      _ ->
        nil
    end
  end

  @doc "Decoded `<tmpdir>/jcode-bg-tasks/*.status.json` for `session_id` (all when nil). `{:ok, list} | :error`."
  def bg_status_files(tmpdir, session_id) do
    dir = Path.join(tmpdir, "jcode-bg-tasks")

    case File.ls(dir) do
      {:ok, names} ->
        files =
          for n <- names,
              String.ends_with?(n, ".status.json"),
              {:ok, s} <- [File.read(Path.join(dir, n))],
              {:ok, %{} = m} <- [JSON.decode(s)],
              session_id == nil or m["session_id"] == session_id,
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

  @doc "Newest swarm snapshot's members (`<state>/swarm/*.json`, by updated_at_unix_ms)."
  def swarm_members(jcode_home, env \\ System.get_env()) do
    dir = if d = env["JCODE_STATE_DIR"], do: Path.join(d, "swarm"), else: Path.join([jcode_home, "state", "swarm"])

    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.ends_with?(&1, ".json"))
        |> Enum.flat_map(fn n ->
          with {:ok, s} <- File.read(Path.join(dir, n)), {:ok, %{} = m} <- JSON.decode(s), do: [m], else: (_ -> [])
        end)
        |> Enum.max_by(&(&1["updated_at_unix_ms"] || 0), fn -> %{} end)
        |> Map.get("members", [])

      _ ->
        []
    end
  end

  def pid_alive?(pid) when is_integer(pid) and pid > 0, do: File.exists?("/proc/#{pid}")
  def pid_alive?(_), do: false
end
