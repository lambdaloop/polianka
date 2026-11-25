defmodule Polianka.Jcode.CgroupMoveScriptTest do
  use ExUnit.Case, async: true

  @script Path.expand("../../scripts/cgroup-move.sh", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "cgm-script-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    stub = Path.join(dir, "rpc.sh")
    # stands in for scripts/rehearsal/rpc.sh: records the expression and prints STUB_OUT
    File.write!(stub, ~S|printf '%s' "$1" > "$CAPTURE"; echo "${STUB_OUT:-ok}"| <> "\n")
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, stub: stub, capture: Path.join(dir, "expr.txt")}
  end

  defp run_script(args, ctx, extra_env \\ []) do
    env = [{"POLIANKA_RPC", ctx.stub}, {"CAPTURE", ctx.capture}] ++ extra_env
    System.cmd("bash", [@script | args], env: env, stderr_to_stdout: true)
  end

  defp expr(ctx), do: File.read!(ctx.capture)

  test "the script parses", _ctx do
    assert {_, 0} = System.cmd("bash", ["-n", @script], stderr_to_stdout: true)
  end

  test "no arguments or an unknown mode prints usage and exits 2", ctx do
    assert {out, 2} = run_script([], ctx)
    assert out =~ "usage: cgroup-move.sh"
    assert {_, 2} = run_script(["bogus"], ctx)
    assert {_, 2} = run_script(["plan", "extra"], ctx)
    assert {_, 2} = run_script(["full", "extra"], ctx)
  end

  test "canary needs exactly one run dir", ctx do
    assert {_, 2} = run_script(["canary"], ctx)
    assert {_, 2} = run_script(["canary", "/tmp/a", "/tmp/b"], ctx)
  end

  test "canary rejects a relative, root, spaced or dotted run dir", ctx do
    assert {out, 2} = run_script(["canary", "relative/dir"], ctx)
    assert out =~ "absolute"
    assert {_, 2} = run_script(["canary", "/"], ctx)
    assert {_, 2} = run_script(["canary", "/tmp/run dir"], ctx)
    assert {out, 2} = run_script(["canary", "/tmp/../etc"], ctx)
    assert out =~ "'..'"
    assert {_, 2} = run_script(["canary", "/tmp/x#{"$"}(id)"], ctx)
    refute File.exists?(ctx.capture)
  end

  test "plan evaluates only the read-only plan call", ctx do
    assert {out, 0} = run_script(["plan"], ctx, [{"STUB_OUT", "cgroup plan: ok"}])
    assert out =~ "cgroup plan: ok"
    assert expr(ctx) =~ "CgroupMove.plan()"
    refute expr(ctx) =~ "CgroupMove.move"
  end

  test "canary moves only the named run dir", ctx do
    assert {_, 0} = run_script(["canary", "/tmp/run-1"], ctx)
    assert expr(ctx) =~ ~s|run = "/tmp/run-1"|
    assert expr(ctx) =~ "CgroupMove.move(run: run)"
    assert expr(ctx) =~ "File.dir?(run)"
  end

  test "full moves every daemon with no run filter", ctx do
    assert {_, 0} = run_script(["full"], ctx)
    assert expr(ctx) =~ "CgroupMove.move()"
    refute expr(ctx) =~ "run = "
  end

  test "an ERROR from the node exits 1", ctx do
    assert {out, 1} = run_script(["full"], ctx, [{"STUB_OUT", "ERROR: boom"}])
    assert out =~ "ERROR: boom"
  end

  test "a failed rpc call exits 1", ctx do
    assert {out, 1} = run_script(["plan"], ctx, [{"POLIANKA_RPC", "/nonexistent/rpc.sh"}])
    assert out =~ "rpc call failed"
  end
end
