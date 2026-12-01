defmodule Polianka.Worktrees.GitPollingTest do
  # the periodic git calls of the worktree layer: the 30 s `worktree list` poll of a repo and the
  # `ls-files` scans of Dirty. A slow or failing git must not pile up calls (it used to: a poll
  # started a list whether or not the last one was done, and every read re-ran a failed scan).
  use ExUnit.Case, async: false

  @moduletag timeout: 120_000

  alias Polianka.TestWait
  alias Polianka.Worktrees
  alias Polianka.Worktrees.{Dirty, TreeList}

  @real_git System.find_executable("git")

  setup do
    tmp = Path.join(System.tmp_dir!(), "pk-gitpoll-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    # the supervisor of Repo servers and Dirty
    start_supervised!(Worktrees)
    prev = for k <- [:dirty_scan_max, :dirty_backoff_ms], do: {k, Application.get_env(:polianka, k)}

    on_exit(fn ->
      System.delete_env("PE_GIT_BIN")

      for {k, v} <- prev,
          do: if(v == nil, do: Application.delete_env(:polianka, k), else: Application.put_env(:polianka, k, v))

      File.rm_rf(tmp)
    end)

    {:ok, tmp: tmp}
  end

  # a git that runs `body` (sh) for the calls it matches and the real git for everything else
  defp fake_git(tmp, body) do
    bin = Path.join(tmp, "bin")
    File.mkdir_p!(bin)
    path = Path.join(bin, "git")
    File.write!(path, "#!/bin/sh\nREAL=#{@real_git}\n" <> body)
    File.chmod!(path, 0o755)
    System.put_env("PE_GIT_BIN", path)
  end

  defp events(log) do
    case File.read(log) do
      {:ok, s} ->
        for line <- String.split(s, "\n", trim: true) do
          [kind, ns] = String.split(line, " ")
          {kind, div(String.to_integer(ns), 1_000_000)}
        end

      _ ->
        []
    end
  end

  # the most calls that were running at the same moment, from "s <ns>" / "e <ns>" lines
  defp max_concurrency(log) do
    events(log)
    |> Enum.sort_by(fn {kind, ms} -> {ms, if(kind == "e", do: 0, else: 1)} end)
    |> Enum.reduce({0, 0}, fn
      {"s", _}, {cur, max} -> {cur + 1, max(max, cur + 1)}
      {"e", _}, {cur, max} -> {cur - 1, max}
    end)
    |> elem(1)
  end

  defp repo!(tmp) do
    repo = Path.join(tmp, "repo")
    File.mkdir_p!(repo)
    for args <- [~w(init -q -b main), ~w(config user.email t@t), ~w(config user.name t)], do: git!(repo, args)
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(repo, ~w(add a.txt))
    git!(repo, ~w(commit -q -m init))
    repo
  end

  defp git!(dir, args),
    do: {_, 0} = System.cmd(@real_git, args, cd: dir, stderr_to_stdout: true, env: Polianka.SafeEnv.env())

  describe "Repo tree list poll" do
    setup %{tmp: tmp} do
      repo = repo!(tmp)
      log = Path.join(tmp, "list.log")
      flag = Path.join(tmp, "armed")
      {:ok, repo: repo, log: log, flag: flag}
    end

    defp start_polling(tmp, repo, flag) do
      {:ok, _} = Worktrees.ensure_repo(repo, spares: 0, cap: 1, poll_ms: 100, pool_dir: Path.join(tmp, "pool"))
      TestWait.until(fn -> Worktrees.status(repo).ready end, 20_000)
      File.write!(flag, "")
    end

    test "a list slower than the poll interval is never started twice at once", ctx do
      %{tmp: tmp, repo: repo, log: log, flag: flag} = ctx

      fake_git(tmp, """
      case "$*" in
        *"worktree list"*)
          if [ -e #{flag} ]; then
            echo "s $(date +%s%N)" >> #{log}
            sleep 0.7
            echo "e $(date +%s%N)" >> #{log}
          fi ;;
      esac
      exec "$REAL" "$@"
      """)

      start_polling(tmp, repo, flag)
      # 100 ms polls over four 0.7 s lists: an unguarded poll would have ~7 of them in flight
      TestWait.until(fn -> Enum.count(events(log), &(elem(&1, 0) == "e")) >= 3 end, 20_000)
      assert max_concurrency(log) == 1
    end

    test "a failing list backs off instead of retrying every poll", ctx do
      %{tmp: tmp, repo: repo, log: log, flag: flag} = ctx

      fake_git(tmp, """
      case "$*" in
        *"worktree list"*)
          if [ -e #{flag} ]; then
            echo "s $(date +%s%N)" >> #{log}
            echo "fatal: broken" >&2
            exit 128
          fi ;;
      esac
      exec "$REAL" "$@"
      """)

      start_polling(tmp, repo, flag)
      TestWait.until(fn -> length(events(log)) >= 3 end, 20_000)
      [{_, t1}, {_, t2}, {_, t3}] = Enum.take(events(log), 3)
      # polls are 100 ms apart: the unguarded code retried at ~100 ms, the backoff waits 2x, then 4x
      assert t2 - t1 >= 150
      assert t3 - t2 >= 300
      assert Worktrees.status(repo).trees_fails >= 2
    end

    test "TreeList reads heads and branches from porcelain output" do
      out = "worktree /a\nHEAD abc\nbranch refs/heads/main\n\nworktree /b\nHEAD def\ndetached\n"
      assert TreeList.heads(out) == [{"/a", "abc"}, {"/b", "def"}]
      assert TreeList.branches(out) == [{"/a", "refs/heads/main"}, {"/b", nil}]
    end

    test "trees_backoff doubles per failure up to the cap" do
      assert TreeList.backoff(1, 100, 10_000) == 200
      assert TreeList.backoff(3, 100, 10_000) == 800
      assert TreeList.backoff(30, 100, 10_000) == 10_000
    end
  end

  describe "Dirty scans" do
    setup %{tmp: tmp} do
      dirs =
        for i <- 1..5 do
          d = Path.join(tmp, "tree#{i}")
          File.mkdir_p!(d)
          d
        end

      {:ok, dirs: dirs, log: Path.join(tmp, "scan.log")}
    end

    test "at most :dirty_scan_max ls-files run at once, the rest queue and still finish", ctx do
      %{tmp: tmp, dirs: dirs, log: log} = ctx
      Application.put_env(:polianka, :dirty_scan_max, 2)

      fake_git(tmp, """
      case "$*" in
        *ls-files*)
          echo "s $(date +%s%N)" >> #{log}
          sleep 0.4
          echo "e $(date +%s%N)" >> #{log}
          printf 'x\\0'
          exit 0 ;;
      esac
      exec "$REAL" "$@"
      """)

      for d <- dirs, do: Dirty.refresh(d)

      TestWait.until(fn -> Enum.all?(dirs, &match?({:ok, ["x"], _}, Dirty.untracked(&1))) end, 20_000)
      assert max_concurrency(log) == 2
      assert length(events(log)) == 10
    end

    test "a failed scan is not re-run by every read while it backs off", ctx do
      %{tmp: tmp, dirs: [dir | _], log: log} = ctx
      Application.put_env(:polianka, :dirty_backoff_ms, 60_000)

      fake_git(tmp, """
      case "$*" in
        *ls-files*)
          echo "s $(date +%s%N)" >> #{log}
          echo "fatal: broken" >&2
          exit 128 ;;
      esac
      exec "$REAL" "$@"
      """)

      Dirty.refresh(dir)
      TestWait.until(fn -> length(events(log)) == 1 and :sys.get_state(Dirty).running == %{} end)

      for _ <- 1..5, do: Dirty.refresh(dir)
      assert {:ok, :unknown, nil} = Dirty.untracked(dir)
      # the casts are handled before get_state answers: a re-run would be in `running` by now
      assert :sys.get_state(Dirty).running == %{}
      assert length(events(log)) == 1

      # forgetting the path (tree recycled) clears the backoff
      Dirty.forget(dir)
      Dirty.refresh(dir)
      TestWait.until(fn -> length(events(log)) == 2 end)
    end

    test "Dirty.backoff doubles per failure up to 5 minutes" do
      Application.put_env(:polianka, :dirty_backoff_ms, 1_000)
      assert Dirty.backoff(1) == 1_000
      assert Dirty.backoff(3) == 4_000
      assert Dirty.backoff(40) == 300_000
    end
  end
end
