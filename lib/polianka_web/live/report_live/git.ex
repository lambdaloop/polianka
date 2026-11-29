defmodule PoliankaWeb.ReportLive.Git do
  @moduledoc """
  Development tab data (spec 2.1, 8.6): a session's commits read from git, per worktree
  `base_commit..last_commit_sha`, with +/− and file counts from `--numstat`. Cached in ETS by
  {repo, base, head}, so a page refresh never re-runs git for an unchanged head. `show/2`
  renders one commit for the diff popup. Every git call is bounded by a timeout and fails soft.
  """

  @table :polianka_report_git
  @timeout 4000
  @max_commits 200
  @max_diff 4000

  @doc "Repo of a worktree row: the absolute path before /dev/worktrees/, or nil."
  def repo_of(%{"path" => p}) when is_binary(p) do
    case String.split(p, "/dev/worktrees/", parts: 2) do
      [r, _] when r != "" -> if File.dir?(r), do: r
      _ -> nil
    end
  end

  def repo_of(_), do: nil

  @doc "Commits of the worktree rows, newest first: [%{sha, msg, at, ins, del, files, paths, repo}]."
  def commits(worktrees) do
    for w <- worktrees || [],
        is_map(w),
        repo = repo_of(w),
        base = w["base_commit"],
        head = w["last_commit_sha"],
        sha?(base) and sha?(head),
        c <- cached({:v2, repo, base, head}, fn -> log(repo, base, head) end) do
      c
    end
    |> Enum.uniq_by(& &1["sha"])
    |> Enum.sort_by(&(&1["at"] || ""), :desc)
  end

  @doc "Parse `git log --numstat --format=%x1e%H%x1f%cI%x1f%s` output."
  def parse_log(out) do
    for chunk <- String.split(out, "\x1e", trim: true),
        [h | rest] = String.split(chunk, "\n"),
        [sha, at, msg] <- [String.split(h, "\x1f", parts: 3)] do
      stats =
        for l <- rest, [a, d, f] <- [String.split(l, "\t", parts: 3)] do
          {int(a), int(d), f}
        end

      %{
        "sha" => sha,
        "at" => at,
        "msg" => msg,
        "ins" => stats |> Enum.map(&elem(&1, 0)) |> Enum.sum(),
        "del" => stats |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
        "files" => length(stats),
        "paths" => Enum.map(stats, &elem(&1, 2)),
        "stat" => Enum.map(stats, fn {a, d, f} -> [f, a, d] end)
      }
    end
  end

  @doc "Files touched across commits (aggregated numstat), most changed lines first: `[%{path, ins, del, n}]`."
  def files_touched(commits) do
    commits
    |> Enum.flat_map(&if is_map(&1), do: &1["stat"] || [], else: [])
    |> Enum.reduce(%{}, fn [f, a, d], acc ->
      Map.update(
        acc,
        f,
        %{"path" => f, "ins" => a, "del" => d, "n" => 1},
        &%{&1 | "ins" => &1["ins"] + a, "del" => &1["del"] + d, "n" => &1["n"] + 1}
      )
    end)
    |> Map.values()
    |> Enum.sort_by(&{-(&1["ins"] + &1["del"]), &1["path"]})
  end

  @doc "One commit for the diff popup: {:ok, %{sha, text, cut}} or :error."
  def show(repo, sha) do
    if is_binary(repo) and is_binary(sha) and sha =~ ~r/^[0-9a-f]{7,40}$/ do
      case git(repo, ["show", "--stat", "--patch", "--format=%H%n%an · %cI%n%n%B", sha]) do
        {:ok, out} ->
          lines = String.split(out, "\n")

          {:ok,
           %{sha: sha, text: lines |> Enum.take(@max_diff) |> Enum.join("\n"), cut: max(length(lines) - @max_diff, 0)}}

        _ ->
          :error
      end
    else
      :error
    end
  end

  # the range comes from event data: only hex object names go into the git argv (never an option or a ref name)
  defp sha?(s), do: is_binary(s) and s =~ ~r/\A[0-9a-f]{7,64}\z/

  defp log(repo, base, head) do
    args = [
      "log",
      "--numstat",
      "-n",
      "#{@max_commits}",
      "--format=%x1e%H%x1f%cI%x1f%s",
      "--end-of-options",
      "#{base}..#{head}"
    ]

    case git(repo, args) do
      {:ok, out} -> {:ok, out |> parse_log() |> Enum.map(&Map.put(&1, "repo", repo))}
      e -> e
    end
  end

  # stderr is discarded in the shell: System.cmd would hand it to the VM's stderr (the journal), one
  # "fatal: Invalid revision range" line per failed read
  defp git(repo, args) do
    t =
      Task.async(fn ->
        Polianka.Safe.run(
          :report_git,
          fn -> System.cmd("sh", ["-c", ~s(exec git "$@" 2>/dev/null), "git", "-C", repo | args]) end,
          {"", 1}
        )
      end)

    case Task.yield(t, @timeout) || Task.shutdown(t, :brutal_kill) do
      {:ok, {out, 0}} -> {:ok, out}
      _ -> :error
    end
  end

  defp int(s),
    do:
      (case Integer.parse(s) do
         {i, _} -> i
         _ -> 0
       end)

  # a good read is kept for the head; a failed one (bad range, git timeout) only for @fail_ms, so the page
  # refreshing every few seconds does not run git again on each render, yet a repo that comes back is read again
  @fail_ms 30_000
  # the cache holds parsed logs: past this many entries it is emptied, so a long-lived node does not keep every head
  @max_entries 500
  defp cached(key, f) do
    case table() == :ok && :ets.lookup(@table, key) do
      [{_, v}] ->
        v

      _ ->
        if failed_recently?(key), do: [], else: read_and_keep(key, f)
    end
  end

  defp read_and_keep(key, f) do
    case f.() do
      {:ok, v} ->
        if table() == :ok, do: keep(key, v)
        v

      _ ->
        if table() == :ok, do: :ets.insert(@table, {{:failed, key}, System.monotonic_time(:millisecond)})
        []
    end
  end

  defp keep(key, v) do
    if :ets.info(@table, :size) >= @max_entries, do: :ets.delete_all_objects(@table)
    :ets.insert(@table, {key, v})
  end

  defp failed_recently?(key) do
    case :ets.lookup(@table, {:failed, key}) do
      [{_, at}] -> System.monotonic_time(:millisecond) - at < @fail_ms
      _ -> false
    end
  rescue
    ArgumentError -> false
  end

  # the table belongs to a small unlinked process, so it outlives the page that made it
  defp table do
    if :ets.whereis(@table) == :undefined do
      me = self()

      pid =
        spawn(fn ->
          try do
            :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
            send(me, {:report_git_table, self()})
            Process.sleep(:infinity)
          rescue
            ArgumentError -> send(me, {:report_git_table, self()})
          end
        end)

      receive do
        {:report_git_table, ^pid} -> :ok
      after
        1000 -> :ok
      end
    end

    if :ets.whereis(@table) == :undefined, do: :error, else: :ok
  end
end
