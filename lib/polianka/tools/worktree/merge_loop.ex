defmodule Polianka.Tools.Worktree.MergeLoop do
  @moduledoc """
  The merge op for hub_worktree: ff, merge, squash and rebase onto a branch with retry when the target moves.
  """

  alias Polianka.Persist.Raw
  alias Polianka.Tools.Worktree.Changes
  alias Polianka.Tools.Worktree.Fail
  alias Polianka.Tools.Worktree.Lifecycle
  alias Polianka.Tools.Worktree.Trees
  alias Polianka.Tools.Worktree.Util
  alias Polianka.Worktrees.Git
  alias Polianka.Worktrees.LandCheck

  @long 600_000
  @strategies ~w(ff merge rebase squash)

  defp branch_hint(repo) do
    case Git.run(repo, ["for-each-ref", "--sort=-committerdate", "--format=%(refname:short)", "refs/heads"]) do
      {:ok, o} ->
        case String.split(o, "\n", trim: true) do
          [] -> "no local branches"
          xs -> "branches: " <> Enum.join(Enum.take(xs, 8), ", ") <> if(length(xs) > 8, do: ", …", else: "")
        end

      _ ->
        "no local branches"
    end
  end

  defp resolve_side(ctx, repo, ref, side) do
    r = String.trim(to_string(ref || ""))

    if r == "",
      do:
        Util.fail("bad_args", "#{side}: a branch, a worktree name#{if side == :from, do: ", a tag or a sha", else: ""}")

    if Regex.match?(~r/[\s\x00]/, r) or String.starts_with?(r, "-"),
      do: Util.fail("bad_args", "#{side}: #{inspect(r)} is not a ref")

    w = Trees.get(ctx, r)
    branch = if w && Trees.repo_of(ctx, w) == repo, do: w["branch"], else: String.replace_prefix(r, "refs/heads/", "")

    case Git.code(repo, ["rev-parse", "--verify", "-q", "refs/heads/#{branch}^{commit}"]) do
      {:ok, 0, o} ->
        %{label: branch, branch: branch, commit: String.trim(o)}

      _ ->
        if side == :into,
          do:
            Util.fail(
              "unknown_ref",
              "into: no local branch or worktree named #{r} in #{Path.basename(repo)} (#{branch_hint(repo)}). The target must be a branch; to start one: hub_worktree{op:\"create\", name, base}."
            )

        case Git.code(repo, ["rev-parse", "--verify", "-q", "#{r}^{commit}"]) do
          {:ok, 0, o} ->
            %{label: r, branch: nil, commit: String.trim(o)}

          _ ->
            Util.fail(
              "unknown_ref",
              "from: #{r} is not a branch, worktree, tag or commit in #{Path.basename(repo)} (#{branch_hint(repo)})."
            )
        end
    end
  end

  defp with_temp_tree(repo, sha, link?, fun) do
    dir =
      Path.join(
        Trees.realpath(System.tmp_dir!()),
        "pk-merge-#{System.unique_integer([:positive])}-#{:erlang.phash2(make_ref())}"
      )

    case Git.run(repo, ["worktree", "add", "-q", "--detach", dir, sha], timeout: @long) do
      {:ok, _} -> :ok
      {:error, e} -> Util.fail("git_failed", "could not create a temporary worktree: #{Util.detail(e)}")
    end

    try do
      if link?, do: Lifecycle.link_deps(repo, dir)
      fun.(dir)
    after
      case Git.run(repo, ["worktree", "remove", "--force", dir], timeout: @long) do
        {:ok, _} -> :ok
        _ -> File.rm_rf(dir)
      end

      Git.run(repo, ["worktree", "prune"])
    end
  end

  defp conflict_of(dir, label, into, what),
    do: %Fail{
      code: "conflict",
      message:
        "#{what} #{label} into #{into} conflicts in #{Changes.conflict_files(dir)}. Nothing changed (the merge ran in a temporary worktree and was aborted; no ref moved). Next: resolve it on a branch of your own: hub_worktree{op:\"merge\", from:\"#{into}\", into:\"<your worktree>\"} fixes the conflicts there, commit, then merge again."
    }

  @doc false
  def merge(ctx, a) do
    strategy = a[:strategy] || "merge"
    strategy = if strategy == "", do: "merge", else: to_string(strategy)

    unless strategy in @strategies,
      do:
        Util.fail(
          "bad_args",
          "strategy: one of #{Enum.join(@strategies, ", ")} (default merge: a fast-forward when the target is simply behind, else a merge commit)"
        )

    repo = merge_repo(ctx, a)
    from = resolve_side(ctx, repo, a.from, :from)
    into = resolve_side(ctx, repo, a.into, :into)

    if from.branch && from.branch == into.branch,
      do: Util.fail("bad_args", "from and into are the same branch (#{into.label})")

    tests = String.trim(to_string(a[:tests] || ""))
    check = if a[:check] in [nil, ""], do: nil, else: to_string(a.check)
    main = Trees.main_branch(repo)

    tests_required!(into, main, tests, check)

    st = %{
      repo: repo,
      from: from,
      into: into,
      strategy: strategy,
      message: merge_message(a, strategy, from, into),
      check: check,
      main: main,
      tests: tests,
      node: a[:node],
      ctx: ctx
    }

    Trees.with_land_lock(ctx, "merge", fn _held -> merge_loop(ctx, st, 0) end)
  end

  defp tests_required!(into, main, tests, check) do
    if into.branch == main and tests == "" and check == nil,
      do:
        Util.fail(
          "tests_required",
          "#{into.label} is the checkout's main branch: say what you ran: {tests:\"<the suites that passed, e.g. ext 906 pass, e2e 124 pass>\"} (or check:\"<command>\" to have it run on the merged result first)"
        )
  end

  defp merge_repo(ctx, a) do
    named = Trees.get(ctx, to_string(a.into)) || Trees.get(ctx, to_string(a.from))

    cond do
      a[:repo] -> Trees.resolve_repo(ctx, Path.expand(to_string(a.repo), ctx[:cwd] || Trees.root(ctx)))
      named -> Trees.repo_of(ctx, named)
      true -> default_repo(ctx)
    end
  end

  defp merge_message(a, strategy, from, into) do
    msg0 =
      if strategy == "squash",
        do: "Squash #{from.label} into #{into.label}",
        else: "Merge #{from.label} into #{into.label}"

    case String.trim(to_string(a[:message] || "")) do
      "" -> msg0
      m -> m
    end
  end

  defp default_repo(ctx) do
    Trees.resolve_repo(ctx, nil)
  rescue
    _ in Fail ->
      known = Trees.known_repos(ctx)

      case known do
        [one] ->
          one

        _ ->
          Util.fail(
            "bad_repo",
            "which repo? #{if known != [], do: "known: #{Enum.map_join(known, ", ", &Path.basename/1)}; ", else: ""}pass repo:<a dir inside it>"
          )
      end
  end

  defp noop(st, before),
    do: %{
      sha: before,
      before: before,
      into: st.into.label,
      from: st.from.label,
      strategy: st.strategy,
      noop: true,
      commits: 0,
      files: 0,
      lines: 0,
      checked: false,
      checked_out_at: nil,
      main: st.into.branch == st.main
    }

  defp merge_loop(_ctx, _st, attempt) when attempt >= 3,
    do: Util.fail("ref_moved", "the target kept moving; nothing changed. Retry.")

  defp merge_loop(ctx, st, attempt) do
    before = Util.gitok!(st.repo, ["rev-parse", "refs/heads/#{st.into.branch}"])

    from_sha =
      if st.from.branch, do: Util.gitok!(st.repo, ["rev-parse", "refs/heads/#{st.from.branch}"]), else: st.from.commit

    if Util.ancestor?(st.repo, from_sha, before) do
      noop(st, before)
    else
      merge_advance(ctx, st, attempt, before, from_sha)
    end
  end

  defp merge_advance(ctx, st, attempt, before, from_sha) do
    can_ff = Util.ancestor?(st.repo, before, from_sha)
    ff_check(st, can_ff, before, from_sha)
    tip = merge_tip(st, can_ff, before, from_sha)

    cond do
      tip == before ->
        noop(st, before)

      not Util.ancestor?(st.repo, before, tip) ->
        Util.fail(
          "rewrites_history",
          "refusing: merging #{st.from.label} would rewrite #{st.into.label} (its tip #{Util.short(before)} is not an ancestor of the result). Nothing changed."
        )

      true ->
        merge_move(ctx, st, attempt, before, tip)
    end
  end

  defp ff_check(%{strategy: "ff"} = st, false, before, from_sha) do
    %{from: from, into: into} = st
    n = Util.count(st.repo, "#{from_sha}..#{before}")

    Util.fail(
      "not_ff",
      "#{into.label} is not an ancestor of #{from.label} (#{into.label} has #{n} commit#{Util.pl(n)} that #{from.label} lacks), so it cannot fast-forward. Nothing changed. Next: strategy:\"merge\" (merge commit), \"rebase\" (replay #{from.label} on #{into.label}, then fast-forward) or \"squash\"."
    )
  end

  defp ff_check(_st, _can_ff, _before, _from_sha), do: :ok

  defp merge_tip(st, can_ff, before, from_sha) do
    strategy = st.strategy
    gate? = gated?(st)
    needs_tree = strategy in ["squash", "rebase"] or (strategy == "merge" and not can_ff) or st.check != nil or gate?

    if needs_tree do
      start_at =
        if strategy == "rebase" or strategy == "ff" or (strategy == "merge" and can_ff), do: from_sha, else: before

      with_temp_tree(st.repo, start_at, st.check != nil or gate?, fn dir ->
        t = merge_build(st, dir, can_ff, before, from_sha)
        merge_check(st, dir)
        t
      end)
    else
      from_sha
    end
  end

  # A merge into main is gated like a land: the land check runs on the merged result before the ref moves.
  defp gated?(st), do: st.into.branch == st.main

  # The caller's check, then for a merge into main the land check on the same merged tree:
  # scripts/land_check.sh (compile, lint and the affected tests). POLIANKA_FAST_GATE=1 keeps it
  # off the full suite unless POLIANKA_FULL_SUITE=1.
  defp merge_check(st, dir) do
    if st.check, do: merge_run!(st, st.check, Util.run_check(st.check, dir), "check")
    if gated?(st), do: merge_gate(st, dir)
    :ok
  end

  defp merge_gate(st, dir) do
    case LandCheck.resolve(nil, st.repo, dir, Polianka.Tools.Worktree.manager?(st.ctx)) do
      {nil, _ms} ->
        :ok

      {cmd, ms} ->
        result = LandCheck.run(st.ctx, "export POLIANKA_FAST_GATE=1; " <> cmd, dir, ms)
        merge_run!(st, cmd, result, "land check")
    end
  end

  defp merge_run!(st, cmd, result, what) do
    case result do
      :ok ->
        :ok

      {:error, why, out} ->
        Util.fail(
          "tests_failed",
          "#{what} `#{cmd}` failed#{why} on the merge of #{st.from.label} into #{st.into.label}; #{st.into.label} was not changed. Fix, then merge again.\n#{Util.tail(out)}"
        )
    end
  end

  defp merge_build(st, dir, can_ff, before, from_sha) do
    case st.strategy do
      "merge" when can_ff -> from_sha
      "merge" -> merge_commit(st, dir, from_sha)
      "squash" -> merge_squash(st, dir, before, from_sha)
      "rebase" -> merge_rebase(st, dir, before)
      "ff" -> from_sha
    end
  end

  defp merge_commit(st, dir, from_sha) do
    case Git.code(dir, ["merge", "--no-ff", "--no-edit", "-m", st.message, from_sha], timeout: @long) do
      {:ok, 0, _} -> Util.gitok!(dir, ["rev-parse", "HEAD"])
      _ -> raise conflict_of(dir, st.from.label, st.into.label, "merging")
    end
  end

  defp merge_squash(st, dir, before, from_sha) do
    case Git.code(dir, ["merge", "--squash", from_sha], timeout: @long) do
      {:ok, 0, _} -> :ok
      _ -> raise conflict_of(dir, st.from.label, st.into.label, "squashing")
    end

    case Git.code(dir, ["diff", "--cached", "--quiet"]) do
      {:ok, 0, _} ->
        before

      _ ->
        case Git.run(dir, ["commit", "-q", "--no-verify", "-m", st.message], timeout: 120_000) do
          {:ok, _} -> Util.gitok!(dir, ["rev-parse", "HEAD"])
          {:error, e} -> Util.fail("commit_failed", "squash commit failed: #{Util.detail(e)}")
        end
    end
  end

  defp merge_rebase(st, dir, before) do
    case Git.code(dir, ["rebase", before], timeout: @long) do
      {:ok, 0, _} ->
        Util.gitok!(dir, ["rev-parse", "HEAD"])

      _ ->
        e = conflict_of(dir, st.from.label, st.into.label, "rebasing")
        Git.code(dir, ["rebase", "--abort"])
        raise e
    end
  end

  defp merge_move(ctx, st, attempt, before, tip) do
    where =
      Enum.find_value(Changes.git_worktrees(st.repo), fn g ->
        if g.branch == st.into.branch and not g.prunable, do: g.path
      end)

    case merge_ref_move(st, attempt, before, tip, where) do
      :retry -> merge_loop(ctx, st, attempt + 1)
      :ok -> merge_done(ctx, st, before, tip, where)
    end
  end

  defp merge_ref_move(st, attempt, before, tip, nil) do
    case Git.code(st.repo, [
           "update-ref",
           "-m",
           "polianka merge #{st.from.label}",
           "refs/heads/#{st.into.branch}",
           tip,
           before
         ]) do
      {:ok, 0, _} ->
        :ok

      _ ->
        if attempt < 2,
          do: :retry,
          else: Util.fail("ref_moved", "#{st.into.label} moved while merging; nothing changed. Retry.")
    end
  end

  defp merge_ref_move(st, attempt, before, tip, where) do
    case Git.code(where, ["merge", "--ff-only", tip], timeout: @long) do
      {:ok, 0, _} ->
        :ok

      {_, _, out} ->
        if String.trim(Util.gitok!(st.repo, ["rev-parse", "refs/heads/#{st.into.branch}"])) != before and attempt < 2,
          do: :retry,
          else:
            Util.fail(
              "ff_failed",
              "fast-forwarding #{st.into.label} to #{Util.short(tip)} in #{where} failed: #{Util.first_lines(out, 6)}. That working tree may have uncommitted edits on the same files; wait for them to commit, then merge again."
            )

      _ ->
        Util.fail("ff_failed", "fast-forwarding #{st.into.label} timed out")
    end
  end

  defp merge_done(ctx, st, before, tip, where) do
    s = Util.shortstat(st.repo, [before, tip])

    res = %{
      sha: tip,
      before: before,
      into: st.into.label,
      from: st.from.label,
      strategy: st.strategy,
      noop: false,
      commits: Util.count(st.repo, "#{before}..#{tip}"),
      files: s.files,
      lines: s.ins + s.del,
      checked: st.check != nil,
      gated: gated?(st),
      checked_out_at: where,
      main: st.into.branch == st.main
    }

    log_merge(ctx, res, st.node, st.tests)
    if st.into.branch == st.main, do: Util.safe(fn -> Polianka.Worktrees.main_moved(st.repo) end)
    res
  end

  defp log_merge(ctx, r, node, tests) do
    Util.safe(fn ->
      f = Path.join(Trees.topic_dir(ctx), "merges.jsonl")
      File.mkdir_p!(Path.dirname(f))

      line = %{
        "at" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "node" => node,
        "from" => r.from,
        "into" => r.into,
        "strategy" => r.strategy,
        "before" => r.before,
        "sha" => r.sha,
        "commits" => r.commits,
        "files" => r.files,
        "lines" => r.lines,
        "tests" => if(tests == "", do: nil, else: tests)
      }

      Raw.append!(:log, f, JSON.encode!(line) <> "\n")
    end)

    if w = Enum.find(Trees.load(ctx), &(&1["branch"] == r.into)),
      do:
        Trees.emit(
          ctx,
          node || w["owner"],
          Trees.payload(w, "committed", %{"sha" => r.sha, "merged_from" => r.from}),
          "worktree #{w["name"]} merged #{r.from} (#{String.slice(r.sha, 0, 8)})"
        )
  end
end
