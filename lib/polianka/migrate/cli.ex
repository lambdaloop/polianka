defmodule Polianka.Migrate.CLI do
  @moduledoc """
  `polianka migrate node-setup` and `polianka migrate config-install <file> [--force]`, run in the live node through `bin/polianka-migrate`
  (`rpc Polianka.Migrate.CLI.main(b64)`). `run/3` returns `{lines, code}` and never touches the terminal, so the
  tests call it directly; `main/1` prints the lines and a final `@@exit <code>` marker the script turns into the
  exit status.

  Refused (exit 2) from inside a topic: the setup changes the hub's topic link, and a run started by a session
  of a topic would change its own hub. The check reads the caller's environment and its ancestors (`/proc`).
  """
  alias Polianka.Migrate.NodeSetup

  @env_markers ~w(POLIANKA_TOPIC POLIANKA_SESSION POLIANKA_JCODE_MANAGER_TOPIC JCODE_SESSION_ID)
  @inside_text "polianka migrate: refused, run it from a plain shell, not from a topic"
  @switches [dry_run: :boolean, force: :boolean]

  @doc """
  Entry of `bin/polianka-migrate`: `b64` is JSON `{argv, env, pid, cwd}`.
  """
  def main(b64) do
    %{"argv" => argv} = req = b64 |> Base.decode64!() |> JSON.decode!()
    {lines, code} = run(argv, req["env"] || %{}, pid: req["pid"], cwd: req["cwd"])
    Enum.each(lines, &IO.puts/1)
    IO.puts("@@exit #{code}")
  end

  @doc "Run one command. Options: `pid` (the caller's OS pid), `cwd` (the caller's dir, for relative paths), `proc_root`, `node_setup` (options of `NodeSetup`)."
  @spec run([String.t()], map, keyword) :: {[String.t()], non_neg_integer}
  def run(argv, env, opts \\ []) do
    {o, rest, _} = OptionParser.parse(argv, strict: @switches)

    if inside_topic?(env, opts), do: {[@inside_text], 2}, else: command(rest, o, opts)
  end

  defp command(["node-setup"], o, opts),
    do: NodeSetup.run(Keyword.put(opts[:node_setup] || [], :dry_run, o[:dry_run] == true))

  defp command(["config-install", file], o, opts) do
    path = Path.expand(file, opts[:cwd] || File.cwd!())

    with {:ok, text} <- File.read(path),
         {:ok, dest, keys} <- Polianka.Config.write_install(text, force: o[:force] == true) do
      {["wrote #{dest}: #{Enum.join(keys, ", ")}"], 0}
    else
      {:error, msgs} when is_list(msgs) -> {["config-install: nothing written" | Enum.map(msgs, &("  " <> &1))], 1}
      {:error, reason} -> {["config-install: cannot read #{path}: #{:file.format_error(reason)}"], 1}
    end
  end

  defp command(_, _o, _opts),
    do: {["usage: polianka migrate node-setup [--dry-run] | config-install <file> [--force]"], 2}

  # -- refusal inside a topic

  @doc "Does the caller's environment or any ancestor process say it runs inside a topic?"
  def inside_topic?(env, opts \\ []) do
    Enum.any?(@env_markers, &present?(env[&1])) or ancestors(opts[:pid], opts[:proc_root] || "/proc", 0)
  end

  defp present?(v), do: is_binary(v) and v != ""

  defp ancestors(nil, _root, _depth), do: false
  defp ancestors(_pid, _root, depth) when depth > 40, do: false

  defp ancestors(pid, root, depth) do
    pid = to_string(pid)

    cond do
      pid in ["", "0", "1"] -> false
      marker_env?(root, pid) or topic_process?(root, pid) -> true
      true -> ancestors(parent(root, pid), root, depth + 1)
    end
  end

  defp marker_env?(root, pid) do
    case File.read(Path.join([root, pid, "environ"])) do
      {:ok, bin} -> bin |> String.split(<<0>>, trim: true) |> Enum.any?(&marker_line?/1)
      _ -> false
    end
  end

  defp marker_line?(line) do
    case String.split(line, "=", parts: 2) do
      [k, v] -> k in @env_markers and v != ""
      _ -> false
    end
  end

  defp topic_process?(root, pid) do
    case File.read(Path.join([root, pid, "cmdline"])) do
      {:ok, bin} ->
        bin |> String.split(<<0>>, parts: 2) |> hd() |> Path.basename() |> then(&(&1 in ["jcode", "polianka-node"]))

      _ ->
        false
    end
  end

  defp parent(root, pid) do
    with {:ok, stat} <- File.read(Path.join([root, pid, "stat"])),
         [_, rest] <- String.split(stat, ") ", parts: 2),
         [_state, ppid | _] <- String.split(rest) do
      ppid
    else
      _ -> nil
    end
  end
end
