defmodule Polianka.Tools.Worktree.Land do
  @moduledoc """
  Landing a worktree onto its repo's main branch, adopting trees, and conflict and overlap reporting.
  """

  alias Polianka.Persist.Raw
  alias Polianka.Tools.Worktree.Changes
  alias Polianka.Tools.Worktree.Lifecycle
  alias Polianka.Tools.Worktree.Trees
  alias Polianka.Tools.Worktree.Util
  alias Polianka.Worktrees.Git
  alias Polianka.Worktrees.LandCheck

  @long 600_000

  # ------------------------------------------------------------------ land / merge

  defp git_on_branch?(repo, main) do
    case Git.run(repo, ["symbolic-ref", "-q", "HEAD"]) do
      {:ok, o} -> String.trim(o) == "refs/heads/" <> main
      _ -> false
    end
  end

  @doc false
  def land(ctx, name, tests, check, node) do
    w = Trees.must(ctx, name)
    repo = Trees.repo_of(ctx, w)
    tests = String.trim(to_string(tests || ""))
    {check, ck_timeout} = LandCheck.resolve(check, repo, w["path"])

    if tests == "" and check == nil,
      do:
        Util.fail(
          "tests_required",
          "say what you ran: hub_worktree{op:\"land\", name:\"#{name}\", tests:\"<the suites that passed, e.g. ext 906 pass, e2e 124 pass>\"} (or check:\"<command>\" to have it run in the worktree first)"
        )

    main = land_main(repo)
    land_clean!(w, repo, main, name)

    # the rebase and the check run outside the land lock (land_loop takes it only to move the ref)
    {sha, before} = land_loop(ctx, w, repo, main, {check, ck_timeout}, 0)
    s = Util.shortstat(repo, [before, sha])
    commits = Util.count(repo, "#{before}..#{sha}")
    rm = Lifecycle.remove(ctx, name, false, node || w["owner"], "landed")
    Util.safe(fn -> Polianka.Worktrees.main_moved(repo) end)

    %{
      sha: sha,
      main: main,
      files: s.files,
      lines: s.ins + s.del,
      commits: commits,
      checked: check != nil,
      removed: rm.removed
    }
  end

  defp land_main(repo) do
    main =
      Trees.main_branch(repo) ||
        Util.fail("no_main", "no main branch in #{repo}: set git config polianka.main to its name")

    if git_on_branch?(repo, main), do: refuse_on_branch(repo, main)

    main
  end

  defp refuse_on_branch(repo, main) do
    Util.fail(
      "release_on_branch",
      "the release checkout #{repo} is on branch #{main}. Detach it (git checkout --detach) so land can move the branch without changing its files. Nothing landed."
    )
  end

  defp land_clean!(w, _repo, _main, name) do
    dirty = Changes.dirty_files(w["path"])

    if dirty != [],
      do:
        Util.fail(
          "dirty",
          "#{name} has uncommitted work (#{Enum.join(Enum.take(dirty, 4), ", ")}#{if length(dirty) > 4, do: ", …", else: ""}). Next: hub_worktree{op:\"commit\", name:\"#{name}\", message:\"<one line>\"}, then land again."
        )
  end

  # rebase and check run in the tree, outside the land lock. The lock is taken only to move the ref, and only if
  # main is still where the rebase started; if main moved, the rebase and the check run again (three tries at most)
  defp land_loop(ctx, w, repo, main, {check, ck_timeout} = ck, attempt) do
    seen = Util.gitok!(repo, ["rev-parse", "refs/heads/" <> main])

    case Git.code(w["path"], ["rebase", main], timeout: @long) do
      {:ok, 0, _} -> :ok
      _ -> rebase_conflict(w, repo, main)
    end

    land_check(check, ck_timeout, w, main)
    new = Util.gitok!(w["path"], ["rev-parse", "HEAD"])

    case move_main(ctx, repo, main, new, seen) do
      :on_branch ->
        refuse_on_branch(repo, main)

      true ->
        {new, seen}

      false when attempt < 2 ->
        land_loop(ctx, w, repo, main, ck, attempt + 1)

      false ->
        Util.fail(
          "ff_failed",
          "moving #{main} to #{w["branch"]} failed: #{main} kept moving while landing (3 tries). Nothing changed. Land again."
        )
    end
  end

  # a ref move: no file or index changes in any checkout; it fails cleanly if main moved meanwhile.
  # The on-branch guard runs again under the lock: a checkout of main made during the rebase or check
  # would have its HEAD moved by update-ref while its index and files stay at the old main.
  defp move_main(ctx, repo, main, new, seen) do
    Trees.with_land_lock(ctx, fn ->
      cond do
        git_on_branch?(repo, main) ->
          :on_branch

        Util.gitok!(repo, ["rev-parse", "refs/heads/" <> main]) != seen ->
          false

        true ->
          match?({:ok, 0, _}, Git.code(repo, ["update-ref", "refs/heads/" <> main, new, seen], timeout: @long))
      end
    end)
  end

  defp land_check(nil, _ck_timeout, _w, _main), do: nil

  defp land_check(check, ck_timeout, w, main) do
    case Util.run_check(check, w["path"], ck_timeout) do
      :ok ->
        :ok

      {:error, why, out} ->
        Util.fail(
          "tests_failed",
          "check `#{check}` failed#{why} after rebasing on #{main}; nothing landed. Fix, commit, land again.\n#{Util.tail(out)}"
        )
    end
  end

  # hub_worktree adopt: a new tree at the release checkout's HEAD that carries its uncommitted tracked diff
  # and its untracked, not-ignored files. It reads the release checkout only; nothing is reset there.
  @doc false
  def adopt(ctx, a) do
    repo = Trees.resolve_repo(ctx, a[:cwd])
    head = Util.gitok!(repo, ["rev-parse", "HEAD"])
    w = Lifecycle.create(ctx, %{name: a.name, purpose: a[:purpose] || "fix", owner: a[:owner], cwd: repo, base: head})
    path = w["path"]

    diff =
      case Git.run(repo, ["diff", "HEAD", "--binary"], timeout: @long) do
        {:ok, o} -> o
        _ -> Util.fail("git_failed", "reading the uncommitted diff of #{repo} failed")
      end

    tracked = String.trim(diff) != ""
    if tracked, do: adopt_apply(a, ctx, repo, path, diff)
    untracked = adopt_untracked(repo)

    for f <- untracked do
      dst = Path.join(path, f)
      File.mkdir_p!(Path.dirname(dst))
      Raw.copy!(:workfile, Path.join(repo, f), dst)
    end

    %{w: w, tracked: tracked, untracked: untracked}
  end

  defp adopt_apply(a, ctx, repo, path, diff) do
    patch = Path.join(Trees.dev(ctx), "adopt-#{a.name}.patch")
    File.mkdir_p!(Path.dirname(patch))
    Raw.write!(:export, patch, diff)

    try do
      case Git.code(path, ["apply", "--binary", patch], timeout: @long) do
        {:ok, 0, _} ->
          :ok

        {_, _, out} ->
          Util.fail("adopt_failed", "applying the diff of #{repo} to #{path} failed: #{Util.first_lines(out, 6)}")
      end
    after
      File.rm(patch)
    end
  end

  # the source set the build guard checks: untracked files under these paths only (not dev/ or var/, not nested trees)
  defp adopt_untracked(repo) do
    case Git.run(
           repo,
           [
             "ls-files",
             "-o",
             "--exclude-standard",
             "-z",
             "--",
             "lib",
             "config",
             "rel",
             "mix.exs",
             "mix.lock",
             "native",
             "priv"
           ],
           timeout: @long
         ) do
      {:ok, o} -> String.split(o, "\0", trim: true)
      _ -> []
    end
  end

  # a rebase of a tree on main conflicted: name the files and the newest main commit since the fork that touches them
  # (the commit that landed first). The rebase is aborted; the tree's own work is untouched.
  defp rebase_conflict(w, repo, main) do
    files = Changes.conflict_list(w["path"])
    Git.code(w["path"], ["rebase", "--abort"])

    landed =
      with [_ | _] <- files,
           {:ok, base} <- Git.run(repo, ["merge-base", w["branch"], main]),
           {:ok, o} <- Git.run(repo, ["log", "-1", "--format=%h %s", String.trim(base) <> ".." <> main, "--" | files]),
           line when line != "" <- String.trim(o) do
        line
      else
        _ -> nil
      end

    names = if files == [], do: "some files", else: Enum.join(files, ", ")

    Util.fail(
      "conflict",
      "rebasing #{w["branch"]} on #{main} conflicts in #{names}. " <>
        if(landed, do: "The commit that landed first: #{landed}. ", else: "") <>
        "Nothing changed (the rebase was aborted). Next: hub_worktree{op:\"merge\", name:\"#{w["name"]}\", from:\"#{main}\"} brings that work into your tree; resolve the conflict there, commit, then land again."
    )
  end
end
