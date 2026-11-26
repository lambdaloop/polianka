defmodule Polianka.Worktrees.SpawnBenchTest do
  @moduledoc """
  Spare-pool spawn time on a real repo on NFS: `git clone --shared` of the jcode checkout
  into var/l2c/jcode-clone (never worktrees of the real checkout). Run with
  `mix test test/worktrees/spawn_bench_test.exs --include bench`.
  """
  use ExUnit.Case, async: false

  alias Polianka.Worktrees

  @moduletag :bench
  @moduletag timeout: 600_000
  @src "/groups/karashchuk/home/karashchukl/projects/pi/jcode"

  setup do
    base = Path.expand("var/l2c")
    clone = Path.join(base, "jcode-clone")
    run = Path.join(base, "run_#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)

    unless File.dir?(Path.join(clone, ".git")) do
      {_, 0} = System.cmd("git", ["clone", "-q", "--shared", "--no-checkout", @src, clone], stderr_to_stdout: true)
      {_, 0} = System.cmd("git", ["checkout", "-q", "-B", "master", "origin/HEAD"], cd: clone, stderr_to_stdout: true)
    end

    start_supervised!(Worktrees)

    on_exit(fn ->
      System.cmd("git", ["worktree", "prune"], cd: clone)
      File.rm_rf(run)
      System.cmd("git", ["worktree", "prune"], cd: clone)
    end)

    {:ok, clone: clone, run: run}
  end

  test "spawn from a ready spare on NFS", %{clone: clone, run: run} do
    {:ok, _} =
      Worktrees.ensure_repo(clone, spares: 2, cap: 3, poll_ms: 0, main: "master", pool_dir: Path.join(run, "pool"))

    {fill_us, _} = :timer.tc(fn -> wait_ready(clone, 2, 4800) end)

    times =
      for i <- 1..String.to_integer(System.get_env("PE_BENCH_N", "6")) do
        if i > 1, do: wait_ready(clone, 1, 4800)

        {us, res} =
          :timer.tc(fn -> Worktrees.spawn(clone, Path.join(run, "w#{i}"), "bench/#{Path.basename(run)}/#{i}") end)

        assert {:ok, %{from_spare: true, path: p}} = res
        assert File.exists?(Path.join(p, "Cargo.toml"))
        us
      end

    ms = Enum.map(times, &div(&1, 1000))
    p50 = Enum.at(Enum.sort(ms), div(length(ms), 2))

    IO.puts(
      "\n[bench] spare fill (2 spares) #{div(fill_us, 1000)} ms, spawns #{inspect(ms)} ms, p50 #{p50} ms, max #{Enum.max(ms)} ms"
    )

    assert Enum.all?(times, &(&1 < 2_000_000))
  end

  defp wait_ready(repo, n, tries) do
    st = Worktrees.status(repo)

    cond do
      Enum.count(st.spares, fn {_, sp} -> sp.state == :ready end) >= n -> st
      tries == 0 -> flunk("spares not ready: #{inspect(st)}")
      true -> Process.sleep(50) && wait_ready(repo, n, tries - 1)
    end
  end
end
