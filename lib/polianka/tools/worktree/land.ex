defmodule Polianka.Tools.Worktree.Land do
  @moduledoc """
  Landing a worktree onto its repo's main branch, adopting trees, and conflict and overlap reporting.
  """

  alias Polianka.Persist.Raw
  alias Polianka.Tools.Worktree.Changes
  alias Polianka.Tools.Worktree.LandJobs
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
  def land(ctx, name, tests, check, node, only \\ nil),
    do: merge_core(ctx, name, tests, check, node, only: only, remove: true)

  @doc """
  The land itself, below any records gate: checks, LandJobs, rebase and move under the land lock, then the tree's
  removal when `remove: true`. Opts `only:` (as for `land/6`) and `remove:`. The records land reconciler calls it with
  `remove: false` and removes in its own step.
  """
  def merge_core(ctx, name, tests, check, node, opts) do
    only = opts[:only]
    remove? = Keyword.get(opts, :remove, true)
    w = Trees.must(ctx, name, only)
    repo = Trees.repo_of(ctx, w)
    tests = String.trim(to_string(tests || ""))
    {check, ck_timeout} = LandCheck.resolve(check, repo, w["path"], Polianka.Tools.Worktree.manager?(ctx))
    require_tests!(tests, check, name)

    main = land_main(repo)
    land_clean!(w, repo, main, name)
    land_overlap!(w, repo, main, name)

    # the land is recorded before it waits for the lock, so its result survives a restart (LandJobs)
    job = LandJobs.queue(ctx.topic, queue_fields(ctx, name, w, repo, main))

    # the rebase, the check and the move run under the land lock, in queue order: a land checks once, against the main
    # it rebased on, and no other land moves main meanwhile
    {sha, before} =
      recorded(job, fn ->
        Trees.with_land_lock(ctx, "land #{name}", fn held ->
          land_loop(ctx, job, w, repo, main, {check, ck_timeout}, 0, held)
        end)
      end)

    # main has the commits now: the land is landed even if the cleanup below fails
    LandJobs.finish(job, "landed", %{"main_sha" => sha, "text" => "Landed #{name} on #{main} at #{Util.short(sha)}"})

    s = Util.shortstat(repo, [before, sha])
    commits = Util.count(repo, "#{before}..#{sha}")
    rm = if remove?, do: Lifecycle.remove(ctx, name, false, node || w["owner"], "landed", only), else: %{removed: false}
    Util.safe(fn -> Polianka.Worktrees.main_moved(repo) end)
    landed_result(sha, main, s, commits, check, rm)
  end

  defp require_tests!(tests, check, name) do
    if tests == "" and check == nil,
      do:
        Util.fail(
          "tests_required",
          "say what you ran: hub_worktree{op:\"land\", name:\"#{name}\", tests:\"<the suites that passed, e.g. ext 906 pass, e2e 124 pass>\"} (or check:\"<command>\" to have it run in the worktree first)"
        )
  end

  defp queue_fields(ctx, name, w, repo, main) do
    %{
      "name" => name,
      "session" => ctx.session_id,
      "repo" => repo,
      "branch" => w["branch"],
      "path" => w["path"],
      "main" => main
    }
  end

  defp landed_result(sha, main, s, commits, check, rm) do
    %{
      sha: sha,
      main: main,
      files: s.files,
      lines: s.ins + s.del,
      commits: commits,
      checked: check != nil,
      removed: rm.removed,
      delete_error: Map.get(rm, :delete_error)
    }
  end

  defp land_main(repo) do
    Trees.main_branch(repo) ||
      Util.fail("no_main", "no main branch in #{repo}: set git config polianka.main to its name")
  end

  defp checkout_ff_failed(repo, main, new, out) do
    Util.fail(
      "ff_failed",
      "the release checkout #{repo} is on #{main}, and fast-forwarding it to #{Util.short(new)} failed: #{Util.first_lines(out, 6)}. Its uncommitted edits probably overlap the landed files. Nothing landed: commit or move those edits, then land again."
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

  # Release checkout on main: landing moves its files, so uncommitted edits there that the landed files also change
  # would make the fast-forward refuse, but only after the gate ran. Refuse here, before the gate and the lock, naming
  # the edited paths and the worktrees that hold the same content.
  defp land_overlap!(w, repo, main, name) do
    if git_on_branch?(repo, main) do
      landed = landed_paths(w["path"], main)
      overlap = Enum.filter(Changes.dirty_paths(repo, landed), &(&1 in landed))

      if overlap != [],
        do:
          Util.fail(
            "release_dirty",
            "the release checkout #{repo} has uncommitted edits to #{overlap_list(overlap)} that #{name} also changes. " <>
              "Nothing ran and nothing landed. Held by #{holders(w, repo, overlap)}. " <>
              "Commit or move those edits, then land #{name} again."
          )
    end

    :ok
  end

  defp landed_paths(path, main) do
    case Git.run(path, ["diff", "--name-only", "--no-renames", "-z", main <> "...HEAD"], timeout: 60_000) do
      {:ok, out} -> String.split(out, <<0>>, trim: true)
      _ -> []
    end
  end

  defp overlap_list(overlap) do
    shown = overlap |> Enum.take(4) |> Enum.join(", ")
    if length(overlap) > 4, do: "#{shown} and #{length(overlap) - 4} more", else: shown
  end

  # for each overlapping path: the worktrees beside the landing tree whose copy of the file has the same content as
  # the release checkout's edit (its owner); none means no worktree holds that edit
  defp holders(w, repo, overlap) do
    trees = Path.dirname(w["path"])

    dirs =
      case File.ls(trees) do
        {:ok, names} -> for n <- names, Path.join(trees, n) != w["path"], do: Path.join(trees, n)
        _ -> []
      end

    overlap
    |> Enum.take(4)
    |> Enum.map_join("; ", fn file ->
      edit = File.read(Path.join(repo, file))
      held = for d <- dirs, match?({:ok, _}, edit), File.read(Path.join(d, file)) == edit, do: Path.basename(d)

      case held do
        [] -> "#{file} in no worktree"
        names -> "#{file} in worktree #{Enum.join(names, ", ")}"
      end
    end)
  end

  # rebase and check run in the tree, under the land lock. The move happens only if main is still where the rebase
  # started (it moves only under this lock, so this holds unless something outside the queue moved it); if it moved,
  # the rebase and the check run again (three tries at most)
  defp land_loop(ctx, job, w, repo, main, {check, ck_timeout} = ck, attempt, held) do
    job = LandJobs.running(job, attempt, first_stage(check))
    seen = Util.gitok!(repo, ["rev-parse", "refs/heads/" <> main])
    rebase_onto(w, repo, main)
    job = LandJobs.set_tip(job, Util.gitok!(w["path"], ["rev-parse", "HEAD"]))

    land_check(ctx, check, ck_timeout, w, main, job)
    new = Util.gitok!(w["path"], ["rev-parse", "HEAD"])
    LandJobs.stage(job, "merge")

    case move_main(ctx, repo, main, new, seen, held) do
      {:checkout_failed, out} ->
        checkout_ff_failed(repo, main, new, out)

      :taken_over ->
        Util.fail(
          "taken_over",
          "the land lock was taken over while #{w["branch"]} was landing (its holder stalled). Nothing changed: land again."
        )

      :diverged ->
        Util.fail(
          "diverged",
          "#{w["branch"]} no longer descends from #{main} after the rebase and the check (something moved its HEAD). Nothing changed: rebase it on #{main} and land again."
        )

      true ->
        {new, seen}

      false when attempt < 2 ->
        land_loop(ctx, job, w, repo, main, ck, attempt + 1, held)

      false ->
        Util.fail(
          "ff_failed",
          "moving #{main} to #{w["branch"]} failed: #{main} kept moving while landing (3 tries). Nothing changed. Land again."
        )
    end
  end

  # Main must still be where the rebase started, else false (land again). A detached release checkout
  # needs only the ref moved (no file or index changes). A release checkout on main (deploys put it back there) is
  # fast-forwarded in place, so its HEAD, index and files move together: update-ref would leave its index and files
  # at the old main. Which of the two is decided here, under the lock, so a switch to main during the rebase or the
  # check is seen.
  defp move_main(_ctx, repo, main, new, seen, held) do
    cond do
      # a takeover while this land stalled: the new holder moves main now, so this land moves nothing
      not held.() ->
        :taken_over

      Util.gitok!(repo, ["rev-parse", "refs/heads/" <> main]) != seen ->
        false

      # the check runs in the tree and may have moved its HEAD: only a descendant of main is ever moved onto
      not match?({:ok, 0, _}, Git.code(repo, ["merge-base", "--is-ancestor", seen, new], timeout: @long)) ->
        :diverged

      git_on_branch?(repo, main) ->
        ff_checkout(repo, new)

      true ->
        match?({:ok, 0, _}, Git.code(repo, ["update-ref", "refs/heads/" <> main, new, seen], timeout: @long))
    end
  end

  # git merge --ff-only checks the whole tree before it writes: when uncommitted edits overlap the landed files it
  # refuses, and main, the index and the files stay as they were
  defp ff_checkout(repo, new) do
    case Git.code(repo, ["merge", "--ff-only", "-q", new], timeout: @long) do
      {:ok, 0, _} -> true
      {_, _, out} -> {:checkout_failed, out}
    end
  end

  # a land with no check goes straight to the merge; with a check, the check's stage markers move it on
  defp first_stage(nil), do: "merge"
  defp first_stage(_check), do: "check"

  defp land_check(_ctx, nil, _ck_timeout, _w, _main, _job), do: nil

  defp land_check(ctx, check, ck_timeout, w, main, job) do
    case LandCheck.run(ctx, check, w["path"], ck_timeout, job["gate_log"], LandJobs.stage_sink(job)) do
      :ok ->
        :ok

      {:error, why, out} ->
        Util.fail(
          "tests_failed",
          "check `#{check}` failed#{why} after rebasing on #{main}; nothing landed. Fix, commit, land again.\nFull gate output: #{job["gate_log"]}\n#{Util.tail(out)}"
        )
    end
  end

  # Runs the land and records how it ends: a failure is recorded with its code and text, then raised again. A land that
  # is killed (a restart) records nothing here: LandJobs.recover/1 ends it on the next read.
  defp recorded(job, fun) do
    fun.()
  rescue
    e ->
      LandJobs.finish(job, "failed", failure(e))
      reraise e, __STACKTRACE__
  catch
    :exit, reason ->
      LandJobs.finish(job, "failed", %{"code" => "error", "text" => "the land stopped: #{inspect(reason)}"})
      exit(reason)
  end

  defp failure(%{code: code, message: msg}), do: %{"code" => to_string(code), "text" => msg}
  defp failure(e), do: %{"code" => "error", "text" => "the land crashed: #{Exception.message(e)}"}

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

  # git exits 1 when a rebase stops on a conflict. Any other failure is a git call that died (Git.exec_isolated and
  # exec_port report that as exit 127): the rebase is aborted and run once more, so a load death is not reported as a
  # conflict. Nothing moves on main here, so the second try is safe.
  defp rebase_onto(w, repo, main, tries \\ 2) do
    case Git.code(w["path"], ["rebase", main], timeout: @long) do
      {:ok, 0, _} ->
        :ok

      {:ok, 1, _} ->
        rebase_conflict(w, repo, main)

      _died when tries > 1 ->
        _ = Git.code(w["path"], ["rebase", "--abort"])
        rebase_onto(w, repo, main, tries - 1)

      other ->
        _ = Git.code(w["path"], ["rebase", "--abort"])

        Util.fail(
          "git_failed",
          "git stopped rebasing #{w["branch"]} on #{main} twice (#{inspect(other, limit: 5)}). Nothing changed: land again."
        )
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
