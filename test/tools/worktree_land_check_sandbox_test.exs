defmodule Polianka.Tools.Worktree.LandCheckSandboxTest do
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000

  alias Polianka.Tools.Ctx
  alias Polianka.Worktrees.LandCheck

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    on_exit(fn ->
      Polianka.Config.put_test(:sandbox, nil)
    end)

    # the last-good-scope memory is a child of the worktree supervisor, which tests do not start
    _ = start_supervised(Polianka.Worktrees.ScopeMemory)
    emit = fn _, _, _, _ -> :ok end
    session = Ctx.build("s1", "t1", tmp, "worker", wt_root: tmp, budget_ms: 120_000, emit: emit)
    manager = Ctx.build("m1", "t1", tmp, "manager", wt_root: tmp, budget_ms: 120_000, emit: emit)
    %{session: session, manager: manager, marker: Path.join(tmp, "ran")}
  end

  defp scope(result), do: Polianka.Config.put_test(:test_land_check_scope_of, fn _ -> result end)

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

  test "a timed-out scope read reuses the last good scope of the session instead of refusing", ctx do
    Polianka.Config.put_test(:sandbox, true)
    scope({:ok, %{sandbox: nil, roots: []}})
    assert :ok = LandCheck.run(ctx.session, "touch '#{ctx.marker}'", ctx.tmp_dir, 10_000)
    File.rm!(ctx.marker)

    scope({:timeout, "the session's runtime did not answer within 10 s"})
    assert :ok = LandCheck.run(ctx.session, "touch '#{ctx.marker}'", ctx.tmp_dir, 10_000)
    assert File.exists?(ctx.marker)
  end

  test "a timed-out scope read with no good scope before refuses and says so", ctx do
    Polianka.Config.put_test(:sandbox, true)
    sid = "fresh-#{System.unique_integer([:positive])}"

    session =
      Ctx.build(sid, "t1", ctx.tmp_dir, "worker",
        wt_root: ctx.tmp_dir,
        budget_ms: 120_000,
        emit: fn _, _, _, _ -> :ok end
      )

    scope({:timeout, "the session's runtime did not answer within 10 s"})

    e =
      assert_raise Polianka.Tools.Worktree.Fail, fn ->
        LandCheck.run(session, "touch '#{ctx.marker}'", ctx.tmp_dir, 10_000)
      end

    assert e.code == "check_sandbox"
    assert e.message =~ "the read timed out"
    assert e.message =~ "no scope was read before to reuse"
    refute File.exists?(ctx.marker)
  end

  test "a timed-out scope read with a good scope over 10 min old refuses and says so", ctx do
    Polianka.Config.put_test(:sandbox, true)
    sid = "stale-#{System.unique_integer([:positive])}"

    session =
      Ctx.build(sid, "t1", ctx.tmp_dir, "worker",
        wt_root: ctx.tmp_dir,
        budget_ms: 120_000,
        emit: fn _, _, _, _ -> :ok end
      )

    old = System.monotonic_time(:millisecond) - 11 * 60 * 1000
    Polianka.Worktrees.ScopeMemory.put(sid, %{sandbox: nil, roots: []}, old)
    scope({:timeout, "the session's runtime did not answer within 10 s"})

    e =
      assert_raise Polianka.Tools.Worktree.Fail, fn ->
        LandCheck.run(session, "touch '#{ctx.marker}'", ctx.tmp_dir, 10_000)
      end

    assert e.code == "check_sandbox"
    assert e.message =~ "over 10 min old"
    refute File.exists?(ctx.marker)
  end

  test "an error scope read refuses even when a good scope was read before", ctx do
    Polianka.Config.put_test(:sandbox, true)
    sid = "errafter-#{System.unique_integer([:positive])}"

    session =
      Ctx.build(sid, "t1", ctx.tmp_dir, "worker",
        wt_root: ctx.tmp_dir,
        budget_ms: 120_000,
        emit: fn _, _, _, _ -> :ok end
      )

    scope({:ok, %{sandbox: nil, roots: []}})
    assert :ok = LandCheck.run(session, "touch '#{ctx.marker}'", ctx.tmp_dir, 10_000)
    File.rm!(ctx.marker)

    scope({:error, "the hub holds no runtime for session #{sid}"})

    e =
      assert_raise Polianka.Tools.Worktree.Fail, fn ->
        LandCheck.run(session, "touch '#{ctx.marker}'", ctx.tmp_dir, 10_000)
      end

    assert e.code == "check_sandbox"
    assert e.message =~ "the read failed with an error"
    refute File.exists?(ctx.marker)
  end

  test "a scope lookup that crashes counts as unknown", ctx do
    Polianka.Config.put_test(:sandbox, true)
    Polianka.Config.put_test(:test_land_check_scope_of, fn _ -> exit(:noproc) end)

    assert_raise Polianka.Tools.Worktree.Fail, fn ->
      LandCheck.run(ctx.session, "touch '#{ctx.marker}'", ctx.tmp_dir, 10_000)
    end

    refute File.exists?(ctx.marker)
  end
end
