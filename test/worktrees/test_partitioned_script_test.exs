defmodule Polianka.Worktrees.TestPartitionedScriptTest do
  # scripts/test_partitioned.sh splits a test file heavier than one batch into chunks that run in their own
  # BEAMs. A chunk excludes the other chunks' tests by line and nothing else, so every test runs in some chunk.
  use ExUnit.Case, async: true

  @script Path.expand("../../scripts/test_partitioned.sh", __DIR__)
  @heavy_lines [4, 6, 8, 11, 14]
  # the fake mix's first lines: drop the task name ("test"), append the rest of the arguments to mix-calls.txt
  @record_args """
  #!/bin/sh
  shift
  echo "$@" >> "$PWD/mix-calls.txt"
  """

  setup do
    repo = Path.join(System.tmp_dir!(), "test_partitioned_#{System.unique_integer([:positive])}")
    bin = Path.join(repo, "bin")
    for dir <- [Path.join(repo, "scripts"), Path.join(repo, "test"), bin], do: File.mkdir_p!(dir)
    File.cp!(@script, Path.join(repo, "scripts/test_partitioned.sh"))
    File.write!(Path.join(repo, "scripts/test_timings.tsv"), "# file\tseconds\ntest/heavy_test.exs\t100\n")

    File.write!(Path.join(repo, "test/heavy_test.exs"), """
    defmodule HeavyTest do
      use ExUnit.Case

      test "a", do: :ok

      test "b", do: :ok

      test("c", do: :ok)

      describe "d" do
        test "e", do: :ok
      end

      property "f", do: :ok
    end
    """)

    File.write!(Path.join(repo, "test/light_test.exs"), "defmodule LightTest do\n  use ExUnit.Case\nend\n")
    # the fake mix records the arguments of each mix test, one line per BEAM
    fake_mix!(bin, "")
    File.chmod!(Path.join(bin, "mix"), 0o755)
    on_exit(fn -> File.rm_rf!(repo) end)
    {:ok, repo: repo, bin: bin}
  end

  test "by default a heavy file runs in chunks whose exclusions together leave every test to exactly one chunk",
       %{repo: repo, bin: bin} do
    {out, 0} = run(repo, bin, [])

    assert out =~ "split test/heavy_test.exs (100 s, 5 tests) into 2 chunks"
    heavy = repo |> calls() |> Enum.filter(&(&1 =~ "test/heavy_test.exs"))
    assert length(heavy) == 2

    ran =
      for call <- heavy do
        refute call =~ "test/light_test.exs"
        assert String.ends_with?(call, "--exclude known_failure")
        excluded = for [_, l] <- Regex.scan(~r/--exclude line:(\d+)/, call), do: String.to_integer(l)
        assert excluded -- @heavy_lines == []
        @heavy_lines -- excluded
      end

    assert ran |> List.flatten() |> Enum.sort() == @heavy_lines
    assert Enum.all?(ran, &(&1 != []))
    assert Enum.any?(calls(repo), &(&1 == "test/light_test.exs --exclude known_failure"))
  end

  test "TEST_SPLIT=0 runs the heavy file whole", %{repo: repo, bin: bin} do
    {out, 0} = run(repo, bin, [{"TEST_SPLIT", "0"}])

    refute out =~ "split "
    assert "test/heavy_test.exs --exclude known_failure" in calls(repo)
  end

  test "a file lighter than the minimum chunk is not split", %{repo: repo, bin: bin} do
    {out, 0} = run(repo, bin, [{"TEST_CHUNK_S", "100"}])

    refute out =~ "split "
    assert "test/heavy_test.exs --exclude known_failure" in calls(repo)
  end

  test "a batch whose BEAM died before its tests finished is rerun whole at once, not in the retry", %{
    repo: repo,
    bin: bin
  } do
    # the light file's first BEAM dies in startup, as mix does when a protocol purge kills its pubsub server
    fake_mix!(bin, """
    case "$*" in *light_test*) if [ ! -e "$PWD/crashed" ]; then touch "$PWD/crashed"; echo "Application mix exited: shutdown"; exit 1; fi;; esac
    echo "Finished in 0.1 seconds"
    """)

    {out, 0} = run(repo, bin, [])

    assert out =~ ~r/CRASHED: batch \d+ exited 1 before its tests finished and was rerun at once \(exit 0\)/
    assert out =~ "Application mix exited: shutdown"
    refute out =~ "RETRY"
    assert Enum.count(calls(repo), &(&1 =~ "test/light_test.exs")) == 2
  end

  test "a batch that crashes again on its rerun fails the run", %{repo: repo, bin: bin} do
    fake_mix!(bin, """
    case "$*" in *light_test*) echo "** (CompileError) boom"; exit 1;; esac
    echo "Finished in 0.1 seconds"
    """)

    {out, 1} = run(repo, bin, [])

    assert out =~ "crashed again on its rerun (exit 1)"
    refute out =~ "RETRY"
    assert Enum.count(calls(repo), &(&1 =~ "test/light_test.exs")) == 2
  end

  test "with the retry off a crashed batch is not rerun", %{repo: repo, bin: bin} do
    fake_mix!(bin, """
    case "$*" in *light_test*) exit 1;; esac
    echo "Finished in 0.1 seconds"
    """)

    {out, 1} = run(repo, bin, [{"TEST_RETRY", "0"}])

    assert out =~ "retry is off"
    assert Enum.count(calls(repo), &(&1 =~ "test/light_test.exs")) == 1
  end

  test "a batch that finished with a failure but no test location fails without a retry", %{repo: repo, bin: bin} do
    fake_mix!(bin, """
    echo "Finished in 0.1 seconds"
    case "$*" in *light_test*) exit 1;; esac
    """)

    {out, 1} = run(repo, bin, [])

    assert out =~ "with no failing test location"
    refute out =~ "RETRY"
    assert Enum.count(calls(repo), &(&1 =~ "test/light_test.exs")) == 1
  end

  defp run(repo, bin, env) do
    System.cmd("bash", [Path.join(repo, "scripts/test_partitioned.sh"), "2", "--exclude", "known_failure"],
      env: [{"PATH", bin <> ":" <> System.get_env("PATH", "")}, {"TEST_SKIP_COMPILE", "1"} | env],
      stderr_to_stdout: true
    )
  end

  # a fake mix that records its arguments like the default one, then runs body
  defp fake_mix!(bin, body) do
    File.write!(Path.join(bin, "mix"), @record_args <> body)
  end

  # every batch runs mix test --no-compile (the tree is compiled once before the batches); the rest of each call
  defp calls(repo) do
    for call <- repo |> Path.join("mix-calls.txt") |> File.read!() |> String.split("\n", trim: true) do
      assert "--no-compile " <> rest = call
      rest
    end
  end
end
