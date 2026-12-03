defmodule Polianka.TopicNode.Flock do
  @moduledoc """
  Advisory file locks held through a child `flock(1)` process.

  The BEAM has no native flock, so each lock is a port running
  `flock -x FILE -c 'echo locked; cat'`. The kernel drops the lock when the
  port closes or the BEAM dies, which is exactly the release-on-crash behaviour
  a node needs. `take/2` must be called by the process that will own the lock.
  """

  @flock "/usr/bin/flock"
  @held_wait 5_000

  @type ref :: port()

  @doc "Take a lock. Options: `:mode` (:exclusive | :shared), `:wait_ms` (0 = do not wait)."
  @spec take(Path.t(), keyword()) :: {:ok, ref} | {:error, :busy | term()}
  def take(path, opts \\ []) do
    mode = if opts[:mode] == :shared, do: "-s", else: "-x"
    wait_ms = opts[:wait_ms] || 0
    File.mkdir_p!(Path.dirname(path))
    wait = if wait_ms > 0, do: ["-w", to_string(max(div(wait_ms, 1000), 1))], else: ["-n"]
    args = wait ++ [mode, path, "-c", "echo locked; cat"]
    port = Port.open({:spawn_executable, @flock}, [:binary, :exit_status, args: args])

    receive do
      {^port, {:data, "locked" <> _}} -> {:ok, port}
      {^port, {:exit_status, 1}} -> {:error, :busy}
      {^port, {:exit_status, code}} -> {:error, {:flock_exit, code}}
    after
      wait_ms + @held_wait ->
        release(port)
        {:error, :busy}
    end
  end

  @doc "Release a lock taken with `take/2`."
  @spec release(ref | nil) :: :ok
  def release(nil), do: :ok

  def release(port) when is_port(port) do
    if Port.info(port) != nil, do: Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "True when another holder keeps an exclusive lock on `path` (a missing file is not held)."
  @spec held?(Path.t()) :: boolean()
  def held?(path) do
    File.exists?(path) and
      match?({_, 1}, System.cmd(@flock, ["-n", "-x", path, "true"], stderr_to_stdout: true, env: []))
  end
end
