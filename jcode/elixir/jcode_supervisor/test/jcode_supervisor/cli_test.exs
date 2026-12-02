defmodule JcodeSupervisor.CLITest do
  use ExUnit.Case, async: true

  import JcodeSupervisor.TestHelpers

  @moduletag timeout: 60_000

  # Runs the real entry point (`JcodeSupervisor.main/0`, which halts the VM) in a separate OS process.
  defp run_cli(root, argv, env) do
    script = Path.join(root, "main.exs")
    File.write!(script, "JcodeSupervisor.main()\n")
    code_paths = for dir <- :code.get_path(), dir = List.to_string(dir), String.contains?(dir, "_build"), do: dir
    args = Enum.flat_map(code_paths, &["-pa", &1]) ++ [script | argv]
    System.cmd(System.find_executable("elixir"), args, env: env, stderr_to_stdout: true)
  end

  setup do
    root = tmp_root()
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    env = [
      {"JCODE_RUNTIME_DIR", root},
      {"XDG_RUNTIME_DIR", root},
      {"JCODE_SUPERVISOR_HEARTBEAT_MS", "100"},
      {"JCODE_SUPERVISOR_HELLO_TIMEOUT_MS", "1500"}
    ]

    %{root: root, log: Path.join(root, "fake.log"), env: env}
  end

  test "server.shutdown: the OS process exits 0 and removes the socket dir", ctx do
    {out, code} = run_cli(ctx.root, [fake(), "--log", ctx.log, "--mode", "shutdown"], ctx.env)
    assert code == 0, out
    assert Enum.sort(File.ls!(ctx.root)) == ["fake.log", "main.exs"]
    [start | _] = read_log(ctx.log)
    assert String.starts_with?(start["env"]["JCODE_SUPERVISOR_SOCK"], ctx.root <> "/jcode-srv_")
  end

  test "a crash exits 1", ctx do
    {out, code} = run_cli(ctx.root, [fake(), "--log", ctx.log, "--mode", "exit", "--code", "7"], ctx.env)
    assert code == 1, out
  end

  test "reload then shutdown exits 0", ctx do
    {out, code} = run_cli(ctx.root, [fake(), "--log", ctx.log, "--mode", "reload", "--mode2", "shutdown"], ctx.env)
    assert code == 0, out
    assert Enum.count(read_log(ctx.log), &(&1["event"] == "start")) == 2
  end

  test "usage error exits 2", ctx do
    {_out, code} = run_cli(ctx.root, [], ctx.env)
    assert code == 2
  end
end
