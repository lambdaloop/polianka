defmodule Polianka.Tools.Worktree.LandCheckSandboxTest do
  use ExUnit.Case, async: false

  alias Polianka.Tools.Ctx
  alias Polianka.Worktrees.LandCheck

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    old = Application.get_env(:polianka, :land_check_scope_of)

    on_exit(fn ->
      if old,
        do: Application.put_env(:polianka, :land_check_scope_of, old),
        else: Application.delete_env(:polianka, :land_check_scope_of)

      Polianka.Config.put_test(:sandbox, nil)
    end)

    emit = fn _, _, _, _ -> :ok end
    session = Ctx.build("s1", "t1", tmp, "worker", wt_root: tmp, budget_ms: 120_000, emit: emit)
    manager = Ctx.build("m1", "t1", tmp, "manager", wt_root: tmp, budget_ms: 120_000, emit: emit)
    %{session: session, manager: manager, marker: Path.join(tmp, "ran")}
  end

  defp scope(result), do: Application.put_env(:polianka, :land_check_scope_of, fn _ -> result end)

  test "the manager check runs on the hub without asking for a sandbox", ctx do
    scope({:error, "must not be asked"})
    assert :ok = LandCheck.run(ctx.manager, "touch '#{ctx.marker}'", ctx.tmp_dir, 10_000)
    assert File.exists?(ctx.marker)
  end

  test "a session whose sandbox is off (nil) runs its check directly", ctx do
    scope({:ok, %{sandbox: nil, roots: []}})
    assert :ok = LandCheck.run(ctx.session, "touch '#{ctx.marker}'", ctx.tmp_dir, 10_000)
    assert File.exists?(ctx.marker)
  end

  test "with sandboxed sessions, an unknown sandbox refuses the check instead of running it unsandboxed", ctx do
    Polianka.Config.put_test(:sandbox, true)
    scope({:error, "the hub holds no runtime for session s1"})

    e =
      assert_raise Polianka.Tools.Worktree.Fail, fn ->
        LandCheck.run(ctx.session, "touch '#{ctx.marker}'", ctx.tmp_dir, 10_000)
      end

    assert e.code == "check_sandbox"
    refute File.exists?(ctx.marker)
  end

  test "a sandbox that cannot be built refuses the check", ctx do
    scope({:ok, %{sandbox: %{}, roots: []}})

    e =
      assert_raise Polianka.Tools.Worktree.Fail, fn ->
        LandCheck.run(ctx.session, "touch '#{ctx.marker}'", ctx.tmp_dir, 10_000)
      end

    assert e.code == "check_sandbox"
    refute File.exists?(ctx.marker)
  end

  test "a scope lookup that crashes counts as unknown", ctx do
    Polianka.Config.put_test(:sandbox, true)
    Application.put_env(:polianka, :land_check_scope_of, fn _ -> exit(:noproc) end)

    assert_raise Polianka.Tools.Worktree.Fail, fn ->
      LandCheck.run(ctx.session, "touch '#{ctx.marker}'", ctx.tmp_dir, 10_000)
    end

    refute File.exists?(ctx.marker)
  end
end
