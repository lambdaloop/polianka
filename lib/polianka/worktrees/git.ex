defmodule Polianka.Worktrees.Git do
  @moduledoc """
  `git` as an OS process under MuonTrap (§13a): every call has a timeout, the whole process
  group is killed on timeout or when the calling process dies. Never a bare `System.cmd`.

  Returns `{:ok, stdout}`, `{:error, {:exit, code, output}}` or `{:error, :timeout}`.
  """
  require Logger

  @default_timeout 30_000

  @doc "Run `git -C dir args...`. Options: `timeout` (ms), `env` (list of {k, v}), `ok_codes`."
  def run(dir, args, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    env = [{"GIT_TERMINAL_PROMPT", "0"}, {"LC_ALL", "C"} | Keyword.get(opts, :env, [])]
    ok_codes = Keyword.get(opts, :ok_codes, [0])
    t0 = System.monotonic_time(:millisecond)

    {out, status} =
      try do
        MuonTrap.cmd(git(), ["-C", dir | args], timeout: timeout, stderr_to_stdout: true, env: env)
      rescue
        e -> {Exception.message(e), 127}
      end

    ms = System.monotonic_time(:millisecond) - t0
    :telemetry.execute([:polianka, :git], %{ms: ms}, %{cmd: hd(args), status: status})

    cond do
      status == :timeout ->
        Logger.warning("git #{Enum.join(args, " ")} in #{dir} timed out after #{timeout} ms")
        {:error, :timeout}

      status in ok_codes ->
        {:ok, out}

      true ->
        {:error, {:exit, status, out}}
    end
  end

  @doc "`git rev-parse` to a sha (trimmed)."
  def rev(dir, ref, opts \\ []) do
    case run(dir, ["rev-parse", "--verify", "--quiet", ref <> "^{commit}"], opts) do
      {:ok, out} -> {:ok, String.trim(out)}
      e -> e
    end
  end

  @doc "True/false for an exit-code-only command (0 = true, 1 = false)."
  def test(dir, args, opts \\ []) do
    case code(dir, args, opts) do
      {:ok, 0, _} -> {:ok, true}
      {:ok, 1, _} -> {:ok, false}
      {:ok, c, out} -> {:error, {:exit, c, out}}
      e -> e
    end
  end

  @doc "Run and return `{:ok, exit_code, output}` (any code) or `{:error, :timeout}`."
  def code(dir, args, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    env = [{"GIT_TERMINAL_PROMPT", "0"}, {"LC_ALL", "C"} | Keyword.get(opts, :env, [])]

    try do
      case MuonTrap.cmd(git(), ["-C", dir | args], timeout: timeout, stderr_to_stdout: true, env: env) do
        {_out, :timeout} -> {:error, :timeout}
        {out, c} -> {:ok, c, out}
      end
    rescue
      e -> {:error, {:exit, 127, Exception.message(e)}}
    end
  end

  @doc """
  Run `fun` while holding the per-repo git lock (one writer per checkout at a time). Callers that
  mutate a checkout (checkout, apply, worktree add) wrap their calls in this so two long-lived
  processes never race on `.git/index.lock`. `timeout` bounds the wait for the lock.
  """
  def serial(dir, fun, timeout \\ 60_000) do
    key = {{__MODULE__, Path.expand(dir)}, self()}
    retries = max(div(timeout, 50), 1)

    case :global.trans(key, fun, [node()], retries) do
      :aborted -> {:error, :lock_timeout}
      r -> r
    end
  end

  defp git, do: System.get_env("PE_GIT_BIN") || System.find_executable("git") || "git"
end
