defmodule Polianka.Worktrees.GitEpipeTest do
  # `git call died (:epipe), retrying once` (168 a day in the live log): MuonTrap acked every chunk of git's
  # output to its port, and that write raced the exit of the muontrap process. Git.exec_port now acks in big
  # batches only, and a runner that died is retried only when it died quickly.
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000
  import ExUnit.CaptureLog
  alias Polianka.Worktrees.Git

  setup do
    prev = Application.get_env(:polianka, :git_quick_death_ms)
    on_exit(fn -> restore(:git_quick_death_ms, prev) end)
  end

  defp restore(k, nil), do: Application.delete_env(:polianka, k)
  defp restore(k, v), do: Application.put_env(:polianka, k, v)

  test "a runner that died late is not run a second time" do
    Application.put_env(:polianka, :git_quick_death_ms, 100)
    n = :counters.new(1, [])

    fun = fn ->
      :counters.add(n, 1, 1)
      Process.sleep(250)
      exit(:epipe)
    end

    log =
      capture_log(fn ->
        assert {:ok, "git call died: :epipe", 127} = Git.exec_isolated(fun, [timeout: 1000], 2)
      end)

    assert :counters.get(n, 1) == 1
    assert log =~ "not retried"
  end

  test "a runner that died quickly is retried and the log says how long it lived" do
    Application.put_env(:polianka, :git_quick_death_ms, 5_000)
    n = :counters.new(1, [])

    fun = fn ->
      :counters.add(n, 1, 1)
      if :counters.get(n, 1) == 1, do: exit(:epipe), else: {:ok, "fine", 0}
    end

    log = capture_log(fn -> assert Git.exec_isolated(fun, [timeout: 1000], 2) == {:ok, "fine", 0} end)
    assert log =~ ~r/died \(:epipe\) after \d+ ms, retrying once/
    assert :counters.get(n, 1) == 2
  end

  test "many concurrent short git calls never lose their runner" do
    repo = File.cwd!()

    log =
      capture_log(fn ->
        results =
          1..2_000
          |> Task.async_stream(fn _ -> Git.run(repo, ["rev-parse", "--is-inside-work-tree"]) end,
            max_concurrency: 32,
            timeout: 120_000
          )
          |> Enum.map(fn {:ok, r} -> r end)

        assert Enum.all?(results, &match?({:ok, "true\n"}, &1)), inspect(Enum.reject(results, &match?({:ok, _}, &1)))
      end)

    refute log =~ "git call died"
  end

  test "output larger than a pipe buffer and a timeout still come back as before" do
    assert {:ok, out} = Git.run(File.cwd!(), ["log", "--format=%H%n%s%n%b", "-n", "200"])
    assert byte_size(out) > 100
    assert {:error, :timeout} = Git.run(File.cwd!(), ["-c", "alias.slow=!sleep 5", "slow"], timeout: 200)
  end
end
