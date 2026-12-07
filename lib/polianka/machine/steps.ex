defmodule Polianka.Machine.Steps do
  @moduledoc """
  The real-world actions of the machine agent (records lane A), one callback per step, so the reconcilers
  (`Polianka.Machine.Release`, `Polianka.Machine.Sandbox`) stay pure decisions plus one call each. `Shell` runs
  `bin/polianka-release` and `bin/polianka-node`; tests pass a fake module in the agent state (`:steps`).

  Every callback gets the agent state map (`%{store:, host:, owner:, steps:, root:, ...}`) first.
  """

  @type st :: map()
  @type status :: %{up: boolean(), busy: boolean(), lease: boolean()}

  @doc "The release `var/releases/current` points at, or nil."
  @callback current(st()) :: String.t() | nil
  @doc "The release this BEAM runs (what a follow restarts onto), or nil when unknown."
  @callback running(st()) :: String.t() | nil
  @doc "True when release `v` is on disk and complete (OneInstallEach: install is skipped then)."
  @callback installed?(st(), String.t()) :: boolean()
  @callback install(st(), String.t(), map()) :: :ok | {:error, String.t()}
  @doc "Boot `v` without starting it; it reads one record of each kind (spec c15)."
  @callback trial(st(), String.t()) :: :ok | {:error, String.t()}
  @callback commit(st(), String.t()) :: :ok | {:error, String.t()}
  @doc "Restart onto `v` at a tool boundary: `:busy` while a tool runs, `:restarting` once a restart is scheduled."
  @callback follow(st(), String.t()) :: :ok | :busy | :restarting | {:error, String.t()}
  @doc "A topic node on this machine: up (answers), busy (a session is live), lease (a TUI is attached)."
  @callback status(st(), topic :: String.t()) :: status()
  @callback start(st(), topic :: String.t()) :: :ok | {:error, exit_code :: integer(), String.t()}
  @callback stop(st(), topic :: String.t()) :: :ok | {:error, String.t()}
  @doc "Topic ids with a node directory on this machine (the nodes `busy?/2` and the backfill look at)."
  @callback topics(st()) :: [String.t()]

  @doc "Run a read; a raise or exit is `{:error, why}` (a transient read failure, not a crash of the pass)."
  def read(fun) do
    {:ok, fun.()}
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, why -> {:error, "exit: #{inspect(why)}"}
  end

  @doc """
  True while any topic node on this machine has a live session (a tool or a memory take runs inside a live turn):
  recs.qnt `canFollow` and `canStop` need `not busy and memTake == 0`. A node that does not answer is not busy;
  a read that fails counts as busy (never restart on a guess).
  """
  def busy?(m, st) do
    case read(fn -> Enum.any?(m.topics(st), &m.status(st, &1).busy) end) do
      {:ok, busy} -> busy
      {:error, _} -> true
    end
  end

  @doc "The steps module of the agent state (default `Shell`)."
  def mod(st), do: Map.get(st, :steps) || __MODULE__.Shell
end

defmodule Polianka.Machine.Steps.Shell do
  @moduledoc "Steps through `bin/polianka-release` and `bin/polianka-node` of the agent's checkout (`st.root`)."
  @behaviour Polianka.Machine.Steps

  @impl true
  def current(st) do
    case release(st, ["current"]) do
      {"", 0} -> nil
      {out, 0} -> String.trim(out)
      _ -> nil
    end
  end

  @impl true
  def running(_st) do
    case System.get_env("RELEASE_ROOT") do
      nil -> nil
      root -> Path.basename(root)
    end
  end

  @impl true
  def installed?(st, v) do
    dir = Path.join(releases(st), v)
    File.exists?(Path.join(dir, ".installed")) or File.exists?(Path.join(dir, "bin/polianka"))
  end

  @impl true
  def install(st, v, data) do
    case data["source"] do
      src when is_binary(src) -> ok(release(st, ["install", v, src], 600))
      _ -> {:error, "wanted release #{v} names no source"}
    end
  end

  @impl true
  def trial(st, v), do: ok(release(st, ["trial", v], 120, [{"POLIANKA_MACHINE_STORE", st[:store_path] || ""}]))

  @impl true
  def commit(st, v), do: ok(release(st, ["commit", v]))

  # The caller (`Polianka.Machine.Release`) checks `Steps.busy?/2` first.
  @impl true
  def follow(st, v) do
    if running(st) == v, do: :ok, else: with(:ok <- ok(release(st, ["follow", v])), do: :restarting)
  end

  @impl true
  def status(st, topic) do
    {out, code} = node(st, ["status", topic])
    up = code == 0
    {_, lease} = node(st, ["lease", topic])
    %{up: up, busy: up and busy?(out), lease: lease == 0}
  end

  @impl true
  def start(st, topic) do
    case node(st, ["start", topic], 60) do
      {_, 0} -> :ok
      {out, code} -> {:error, code, tail(out)}
    end
  end

  @impl true
  def stop(st, topic), do: ok(node(st, ["stop", topic]))

  @impl true
  def topics(_st) do
    dir = topics_dir()

    case File.ls(dir) do
      {:ok, names} -> Enum.filter(names, &File.exists?(Path.join([dir, &1, "cli.sock"])))
      {:error, _} -> []
    end
  end

  # Same default as bin/polianka-node.
  defp topics_dir do
    System.get_env("POLIANKA_TOPICS_DIR") ||
      Path.join(["/nvme1", System.get_env("USER") || "polianka", "polianka-data/topics"])
  end

  # `live` of the node's status JSON (sessions with a live turn). Unreadable status of an up node counts as busy.
  defp busy?(out) do
    case JSON.decode(out) do
      {:ok, %{"live" => n}} when is_integer(n) -> n > 0
      _ -> true
    end
  end

  defp tail(out) do
    out = String.trim(out)
    if String.length(out) > 400, do: String.slice(out, -400..-1//1), else: out
  end

  defp ok({_out, 0}), do: :ok
  defp ok({out, code}), do: {:error, "exit #{code}: #{tail(out)}"}

  defp releases(st), do: System.get_env("POLIANKA_RELEASES") || Path.join(st.root, "var/releases")
  defp release(st, args, t \\ 30, env \\ []), do: run(st, "polianka-release", args, t, env)
  defp node(st, args, t \\ 30), do: run(st, "polianka-node", args, t, [])

  defp run(st, script, args, t, env) do
    bin = Path.join([st.root, "bin", script])
    System.cmd("timeout", [to_string(t), bin | args], stderr_to_stdout: true, env: env)
  rescue
    e -> {Exception.message(e), 127}
  end
end
