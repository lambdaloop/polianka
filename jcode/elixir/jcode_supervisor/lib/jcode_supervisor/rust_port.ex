defmodule JcodeSupervisor.RustPort do
  @moduledoc """
  Starts jcode Rust through a Port (`spawn_executable`, `:exit_status`). The Port delivers `{port, {:data, _}}`
  for Rust's stdout (the caller discards it) and `{port, {:exit_status, code}}` when it exits. Rust's stderr is not
  redirected, so it goes to the supervisor's stderr. The environment is the supervisor's own plus
  `JCODE_SUPERVISOR_SOCK`, `JCODE_GENERATION` and, on a reload only, `JCODE_RELOAD_TOKEN`; the variables the release
  start script sets for the VM are removed.
  """

  @release_vars ~w(ROOTDIR BINDIR EMU PROGNAME)

  @doc """
  Starts `binary` with `args`. Options: `:socket` (path), `:generation`, `:reload_token` (nil on a fresh start),
  `:env` (extra `{name, value}` pairs, for tests). Returns `{:ok, port, os_pid}` or `{:error, reason}`.
  """
  @spec open(String.t(), [String.t()], keyword()) :: {:ok, port(), non_neg_integer()} | {:error, term()}
  def open(binary, args, opts) do
    env =
      [
        {"JCODE_SUPERVISOR_SOCK", Keyword.fetch!(opts, :socket)},
        {"JCODE_GENERATION", Integer.to_string(Keyword.fetch!(opts, :generation))},
        {"JCODE_RELOAD_TOKEN", Keyword.get(opts, :reload_token)}
      ] ++ release_env_removals() ++ Keyword.get(opts, :env, [])

    port_opts = [:binary, :exit_status, :use_stdio, :hide, args: args, env: Enum.map(env, &env_pair/1)]

    try do
      port = Port.open({:spawn_executable, binary}, port_opts)
      {:os_pid, os_pid} = Port.info(port, :os_pid)
      {:ok, port, os_pid}
    rescue
      e in ErlangError -> {:error, e.original}
      e in ArgumentError -> {:error, Exception.message(e)}
    end
  end

  @doc "Sends SIGKILL to an OS process."
  @spec kill(non_neg_integer()) :: :ok
  def kill(os_pid) do
    System.cmd(System.find_executable("kill") || "/bin/kill", ["-KILL", Integer.to_string(os_pid)],
      stderr_to_stdout: true
    )

    :ok
  end

  @doc "Closes the port if it is still open (Rust then reads EOF on stdin)."
  @spec close(port() | nil) :: :ok
  def close(nil), do: :ok

  def close(port) do
    Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  # Started from the release, the VM carries RELEASE_* and the erlexec variables: keep them away from Rust.
  @doc false
  def release_env_removals do
    if System.get_env("RELEASE_ROOT") do
      release = for {name, _} <- System.get_env(), String.starts_with?(name, "RELEASE_"), do: name
      Enum.map(release ++ @release_vars, &{&1, nil})
    else
      []
    end
  end

  defp env_pair({name, nil}), do: {String.to_charlist(name), false}
  defp env_pair({name, value}), do: {String.to_charlist(name), String.to_charlist(value)}
end
