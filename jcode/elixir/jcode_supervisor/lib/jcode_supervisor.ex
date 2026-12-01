defmodule JcodeSupervisor do
  @moduledoc """
  jcode Elixir: the process parent of jcode Rust (protocol channel A, `jcode/protocol/supervisor.v1.schema.json`).

  Command line (release): `jcode-supervisor <rust-binary> [rust args...]`. It starts jcode Rust under a
  `JcodeSupervisor.Parent`, which serves the supervisor socket, keeps it running across reloads and halts the VM
  when jcode Rust is gone: exit 0 after `server.shutdown`, 1 otherwise. Logs go to stderr.
  """

  alias JcodeSupervisor.Parent

  @doc "Release entry: reads `System.argv/0` and never returns."
  def main, do: main(System.argv())

  @doc "Starts the supervisor for `[binary | args]` and blocks until it halts the VM."
  @spec main([String.t()], keyword()) :: term()
  def main(argv, opts \\ []) do
    halt = Keyword.get(opts, :halt, &halt_vm/1)

    case argv do
      [binary | args] when binary != "" ->
        {:ok, _} = Application.ensure_all_started(:jcode_supervisor)
        run(resolve(binary), args, halt)

      _ ->
        IO.puts(:stderr, "usage: jcode-supervisor <rust-binary> [rust args...]")
        halt.(2)
    end
  end

  defp run(binary, args, halt) do
    case Parent.start(binary: binary, args: args, halt: halt) do
      {:ok, pid} ->
        ref = Process.monitor(pid)

        receive do
          # A normal end means the parent has already called `halt` with its exit code.
          {:DOWN, ^ref, :process, ^pid, :normal} -> :ok
          {:DOWN, ^ref, :process, ^pid, _crash} -> halt.(1)
        end

      {:error, reason} ->
        IO.puts(:stderr, "jcode-supervisor: cannot start: #{inspect(reason)}")
        halt.(1)
    end
  end

  defp resolve(binary) do
    if String.contains?(binary, "/"), do: Path.expand(binary), else: System.find_executable(binary) || binary
  end

  # Let the log handler write out what is queued before the VM goes away.
  defp halt_vm(code) do
    _ = :logger_std_h.filesync(:default)
    System.halt(code)
  end
end
