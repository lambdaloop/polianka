defmodule Polianka.Tools.Worktree.Lifecycle do
  @moduledoc """
  Creating a worktree (branch, tree, dependency links, node-local build dirs) and removing one.
  """

  alias Polianka.Persist.Raw

  require Logger

  alias Polianka.Tools.Worktree.Changes
  alias Polianka.Tools.Worktree.Fail
  alias Polianka.Tools.Worktree.Trees
  alias Polianka.Tools.Worktree.Util
  alias Polianka.Worktrees.Git

  @dep_links ["node_modules", "ext/node_modules", "e2e/node_modules", "hub/.pixi", "deps", ".pixi"]
  # the create waits this long for the repo's git lane (the SDK call budget is 120 s); past it the
  # create fails with create_timeout. Git fallbacks use @git_ms, not the 600 s wait they had before.
  @create_ms 60_000
  @git_ms 60_000
  # worktree remove in trash_tree keeps the old 10 min budget: it runs in the background and is not on the create path
  @remove_ms 600_000
  @parallel ["-c", "checkout.workers=32", "-c", "checkout.thresholdForParallelism=64"]
  @purposes ~w(experiment suggestion fix)

  # ------------------------------------------------------------------ create

  @doc false
  def create(ctx, a) do
    name = a.name
    unless Util.slug?(name, 48), do: Util.fail("bad_name", "name: a slug (a-z, 0-9, . _ -), at most 48 chars")
    purpose = a[:purpose] || "experiment"
    unless purpose in @purposes, do: Util.fail("bad_purpose", "purpose: one of #{Enum.join(@purposes, ", ")}")
    repo = Trees.resolve_repo(ctx, a[:cwd])
    path = Path.join(Trees.wt_dir(repo), name)
    branch = Trees.branch_of(ctx, name)
    {adopt, reattach} = existing_state(repo, path, branch)
    create_guard(ctx, name, repo, path, branch, {adopt, reattach})
    b = a[:base] || default_base(repo)
    base = resolve_base(repo, b)
    base = if adopt, do: Trees.merge_base(repo, path, base), else: base
    based = Changes.based_on_tree(ctx, repo, b)
    File.mkdir_p!(Trees.wt_dir(repo))
    from_spare = if adopt, do: false, else: create_tree(ctx, repo, path, branch, base, reattach)
    created = DateTime.utc_now() |> DateTime.to_iso8601()

    w = new_tree(a, name, path, branch, base, purpose, created, repo)

    link_deps(repo, path)
    _ = Git.write_owner(path, ctx[:session_id], ctx[:topic], %{"purpose" => purpose, "created" => created})
    Polianka.Worktrees.refresh_trees(repo)
    local = localize_build_dirs(ctx.topic, repo, path, name)
    seeding = seed_build(repo, path)
    Trees.emit(ctx, w["owner"], Trees.payload(w, "created"), "worktree #{name} created (#{purpose})")

    w
    |> Map.put("from_spare", from_spare)
    |> Map.put("seeding", seeding)
    |> Map.put("local_build", local)
    |> Map.put("based_on", based)
  end

  defp new_tree(a, name, path, branch, base, purpose, created, repo) do
    %{
      "name" => name,
      "path" => path,
      "branch" => branch,
      "base_commit" => base,
      "owner" => a[:owner],
      "purpose" => purpose,
      "created_at" => created,
      "repo" => repo,
      "last_commit" => nil,
      "suggestion" => nil,
      "diff_lines" => 0,
      "diff_files" => 0
    }
  end

  defp resolve_base(repo, b) do
    case Git.run(repo, ["rev-parse", "--verify", b <> "^{commit}"], timeout: 10_000) do
      {:ok, o} -> String.trim(o)
      {:error, e} -> Util.fail("bad_base", "base #{b} is not a commit: #{Util.detail(e)}")
    end
  end

  # idempotent: a tree left on disk by an earlier create that died before registering (same path, on this
  # topic's branch for the name) is adopted, not refused. A branch of this name with no tree on disk is kept
  # work (the prune deleted its tree in place): it is checked out at its tip instead of making a new branch.
  defp existing_state(repo, path, branch) do
    adopt = File.exists?(path) and tree_branch(path) == branch
    reattach = not adopt and not File.exists?(path) and Trees.branch_exists?(repo, branch)
    {adopt, reattach}
  end

  defp create_guard(ctx, name, repo, path, branch, {adopt, reattach}) do
    if not adopt and Trees.get(ctx, name),
      do: Util.fail("exists", "worktree #{name} already exists (hub_worktree{op:\"list\"})")

    if File.exists?(path) and not adopt, do: Util.fail("exists", "#{path} already exists on disk")

    if not adopt and not reattach and Trees.branch_exists?(repo, branch),
      do:
        Util.fail(
          "branch_exists",
          "branch #{branch} already exists: pick another name (hub_worktree{op:\"list\"} shows the trees)"
        )
  end

  defp create_tree(ctx, repo, path, branch, base, reattach) do
    try do
      if reattach, do: reattach_tree(repo, path, branch), else: add_tree(ctx, repo, path, branch, base)
    rescue
      e in Fail -> reraise e, __STACKTRACE__
      e -> Util.fail("git_failed", "creating the worktree failed: #{Exception.message(e)}")
    catch
      k, e -> Util.fail("git_failed", "creating the worktree failed: #{k} #{inspect(e, limit: 8)}")
    end
  end

  # the default base is the main branch tip (rule 2), not the checkout's HEAD
  defp default_base(repo) do
    case Trees.main_branch(repo) do
      nil -> "HEAD"
      m -> "refs/heads/" <> m
    end
  end

  defp tree_branch(path) do
    case Git.run(path, ["rev-parse", "--abbrev-ref", "HEAD"], timeout: 10_000) do
      {:ok, o} -> String.trim(o)
      _ -> nil
    end
  end

  # the spare pool first (a `worktree move` + `git branch`, no checkout); git directly when
  # the pool is not running, has no main branch, or fails
  defp add_tree(ctx, repo, path, branch, base) do
    wait = Map.get(ctx, :create_wait_ms, @create_ms)

    case pool_add(ctx, repo, path, branch, base, wait) do
      {:ok, %{path: _} = i} ->
        Map.get(i, :from_spare, false)

      # the lane still holds this spawn: a git fallback here would build the same path under it
      {:error, :timeout} ->
        Util.fail(
          "create_timeout",
          "the repo's git lane did not answer within #{div(wait, 1000)} s (other git work is queued); " <>
            "run the same create again, a tree that finished meanwhile is adopted"
        )

      _ ->
        git_add(repo, path, branch, base)
    end
  end

  defp pool_add(ctx, repo, path, branch, base, wait) do
    owner = ctx[:owner_pid] || Process.whereis(Polianka.Worktrees) || self()

    case Polianka.Worktrees.spawn(repo, path, branch, base: base, owner: owner, timeout: wait) do
      {:ok, %{path: _} = i} -> {:ok, i}
      {:pending, h} -> Polianka.Worktrees.await(repo, h, wait)
      {:ok, h} -> Polianka.Worktrees.await(repo, h, wait)
      e -> e
    end
  rescue
    e -> {:error, e}
  catch
    _, e -> {:error, e}
  end

  # checks an existing branch out at its tip in a new tree (no -b: the branch already exists)
  defp reattach_tree(repo, path, branch) do
    with {:ok, _} <- Git.run(repo, ["worktree", "add", "-q", "--no-checkout", path, branch], timeout: @git_ms),
         {:ok, _} <- Git.run(path, @parallel ++ ["checkout", "-q", "-f"], timeout: @git_ms) do
      false
    else
      {:error, e} -> Util.fail("git_failed", "reattaching branch #{branch} failed: #{Util.detail(e)}")
    end
  end

  defp git_add(repo, path, branch, base) do
    if File.exists?(path) and not File.exists?(Path.join(path, ".git")), do: File.rm_rf(path)

    with {:ok, _} <-
           Git.run(repo, ["worktree", "add", "-q", "--no-checkout", "-b", branch, path, base], timeout: @git_ms),
         {:ok, _} <- Git.run(path, @parallel ++ ["checkout", "-q", "-f"], timeout: @git_ms) do
      false
    else
      {:error, e} -> Util.fail("git_failed", "git worktree add failed: #{Util.detail(e)}")
    end
  end

  @doc """
  Where a mix project's prebuilt `_build` comes from: the checkout's `_build` when it has an
  env dir, else the newest `var/build/*` lane build, else `_build_lead`. nil when none.
  """
  def build_source(repo) do
    has_env = fn d -> File.dir?(d) and Enum.any?(~w(dev test), &File.dir?(Path.join([d, &1, "lib"]))) end
    main = Path.join(repo, "_build")

    lanes =
      ls_dir(Path.join(repo, "var/build"))
      |> Enum.map(&Path.join([repo, "var/build", &1]))
      |> Enum.filter(has_env)
      |> Enum.sort_by(&mtime/1, :desc)

    Enum.find([main] ++ lanes ++ [Path.join(repo, "_build_lead")], has_env)
  end

  defp ls_dir(d),
    do:
      (case File.ls(d) do
         {:ok, l} -> l
         _ -> []
       end)

  defp mtime(d),
    do:
      (case File.stat(d, time: :posix) do
         {:ok, s} -> s.mtime
         _ -> 0
       end)

  @doc """
  Seed a mix worktree's `_build` (when absent or empty) from `build_source/1` in a background task (a private copy,
  `cp -a --reflink=auto`, 16 libs at a time: ~7 s on NFS for this hub). While it runs
  `<wt>/_build/.polianka-seeding` exists; when done `.polianka-seeded` holds the source and ms.
  `deps` stays a link (copying it costs 80+ s; mix compiles deps into `_build`, not `deps`).
  Returns true when seeding started.
  """
  def seed_build(repo, path) do
    src =
      File.exists?(Path.join(repo, "mix.exs")) and not nonempty_dir?(Path.join(path, "_build")) and build_source(repo)

    if src do
      dst = Path.join(path, "_build")
      File.mkdir_p!(dst)
      Raw.write!(:marker, Path.join(dst, ".polianka-seeding"), src)
      Task.start(fn -> do_seed(src, dst) end)
      true
    else
      false
    end
  end

  @doc false
  def do_seed(src, dst) do
    t0 = System.monotonic_time(:millisecond)

    jobs =
      for env <- ls_dir(src),
          env in ~w(dev test),
          File.dir?(Path.join([src, env, "lib"])),
          lib <- ls_dir(Path.join([src, env, "lib"])),
          do: {env, lib}

    copy_libs(jobs, src, dst)
    absolutize_all(jobs, src, dst)

    ms = System.monotonic_time(:millisecond) - t0
    Raw.write(:marker, Path.join(dst, ".polianka-seeded"), "#{src} #{ms} ms\n")
    File.rm(Path.join(dst, ".polianka-seeding"))
    Logger.info("worktree: seeded #{dst} from #{src} in #{ms} ms")
    ms
  rescue
    e ->
      File.rm(Path.join(dst, ".polianka-seeding"))
      Logger.warning("worktree: seeding #{dst} failed: #{Exception.message(e)}")
      0
  end

  defp copy_libs(jobs, src, dst) do
    for env <- Enum.uniq(Enum.map(jobs, &elem(&1, 0))), do: File.mkdir_p(Path.join([dst, env, "lib"]))

    jobs
    |> Task.async_stream(
      fn {env, lib} ->
        System.cmd("cp", ["-a", "--reflink=auto", Path.join([src, env, "lib", lib]), Path.join([dst, env, "lib"])],
          stderr_to_stdout: true,
          env: Polianka.SafeEnv.env()
        )
      end,
      max_concurrency: 16,
      timeout: :infinity
    )
    |> Stream.run()
  end

  defp absolutize_all(jobs, src, dst) do
    repo = source_repo(src)
    wt = Path.dirname(dst)

    for {env, lib} <- jobs,
        dst_lib = Path.join([dst, env, "lib", lib]),
        match?({:ok, %File.Stat{type: :directory}}, File.lstat(dst_lib)),
        do: absolutize_links(Path.join([src, env, "lib", lib]), dst_lib, repo, wt)
  end

  # The checkout a build source belongs to: its nearest ancestor with a mix.exs.
  defp source_repo(src) do
    src
    |> Path.expand()
    |> Stream.iterate(&Path.dirname/1)
    |> Enum.take_while(&(&1 != "/"))
    |> Enum.find(&File.exists?(Path.join(&1, "mix.exs")))
  end

  @doc """
  Rewrite the relative symlinks (mix's `priv` links) of one copied lib dir to absolute ones. A relative link is
  only right at its source depth: a lane build (`var/build/<lane>`) links 6 levels up, a worktree's `_build` is 4
  deep, so a copied relative link dangles. A target inside the source checkout maps to the same path in the
  worktree (its own `priv`, its `deps` link). A lane build's own app links into its lane checkout
  (`var/wt/<lane>/priv`), which maps to the worktree's same path. Any other target keeps its resolved absolute path.
  """
  def absolutize_links(src_lib, dst_lib, repo, wt) do
    for name <- ls_dir(dst_lib),
        link = Path.join(dst_lib, name),
        {:ok, target} <- [File.read_link(link)],
        Path.type(target) == :relative do
      new = worktree_target(Path.expand(target, src_lib), repo, wt)

      with :ok <- File.rm(link), :ok <- Raw.symlink(:workfile, new, link) do
        :ok
      else
        err -> Logger.warning("worktree: could not relink #{link} -> #{new}: #{inspect(err)}")
      end
    end
  end

  defp worktree_target(abs, repo, wt) do
    if repo && String.starts_with?(abs, repo <> "/") do
      case Path.split(Path.relative_to(abs, repo)) do
        ["var", "wt", _lane | rest] when rest != [] -> Path.join([wt | rest])
        parts -> Path.join([wt | parts])
      end
    else
      abs
    end
  end

  @doc "A fresh worktree has no dependencies: link them (and the repo's `env_links` config) from the checkout and exclude the links."
  def link_deps(repo, path) do
    linked =
      for rel <- @dep_links ++ List.wrap(Polianka.Config.repo(repo, :env_links)),
          is_binary(rel),
          Path.type(rel) == :relative,
          ".." not in Path.split(rel),
          src = Path.join(repo, rel),
          dst = Path.join(path, rel),
          File.exists?(src),
          not File.exists?(dst),
          File.dir?(Path.dirname(dst)),
          Raw.symlink(:workfile, src, dst) == :ok,
          do: rel

    exclude_links(repo, linked)
    linked
  end

  # the links stay out of `git status` and commits: one line each in the checkout's info/exclude
  defp exclude_links(_repo, []), do: :ok

  defp exclude_links(repo, linked) do
    case Git.run(repo, ["rev-parse", "--git-path", "info/exclude"], timeout: 10_000) do
      {:ok, o} ->
        f = Path.expand(String.trim(o), repo)

        cur =
          case File.read(f) do
            {:ok, c} -> c
            _ -> ""
          end

        have = cur |> String.split("\n") |> Enum.map(&String.trim/1) |> MapSet.new()
        add = linked |> Enum.map(&("/" <> &1)) |> Enum.reject(&MapSet.member?(have, &1))

        if add != [] do
          File.mkdir_p(Path.dirname(f))
          sep = if cur != "" and not String.ends_with?(cur, "\n"), do: "\n", else: ""
          Raw.append(:workfile, f, "#{sep}# polianka: worktree links\n#{Enum.join(add, "\n")}\n")
        end

      _ ->
        :ok
    end
  end

  @doc """
  What `create/2` does to a new tree's files, for a tree made another way (a build session's tree at launch): link
  `deps`, `node_modules` and `.pixi`, put `_build`/`target` on node-local disk and seed `_build`.
  Returns `%{local: [dir], seeding: boolean}`.
  """
  def prepare_tree(repo, path, name, topic) do
    link_deps(repo, path)
    local = localize_build_dirs(topic, repo, path, name)
    %{local: local, seeding: seed_build(repo, path)}
  end

  # Per-tree build outputs on node-local disk: the tree's `_build` (mix) and `target` (cargo) are symlinks to
  # <tree_build_root>/<repo>/<topic>/<tree>/<dir>, so the build's many small files stay off NFS. Removing the tree
  # removes only the symlink. Returns the local dirs made ([] when the host has no node-local disk).
  defp localize_build_dirs(topic, repo, path, name) do
    dirs =
      for {dir, marker} <- [{"_build", "mix.exs"}, {"target", "Cargo.toml"}],
          File.exists?(Path.join(repo, marker)),
          do: dir

    root = if dirs != [], do: tree_build_root()

    local =
      if root do
        for dir <- dirs,
            link = Path.join(path, dir),
            not lexists?(link),
            target = Path.join([root, Path.basename(repo), topic, name, dir]),
            File.mkdir_p(target) == :ok,
            Raw.symlink(:workfile, target, link) == :ok,
            do: {dir, target}
      else
        []
      end

    if local != [], do: link_tree_roots(Path.join([root, Path.basename(repo), topic, name]), path)
    exclude_links(repo, Enum.map(local, &elem(&1, 0)))
    Enum.map(local, &elem(&1, 1))
  end

  # Mix writes the `priv` and `deps` links in `_build` relative to the tree (`../../../../priv`). With `_build` on
  # node-local disk those resolve inside the node-local tree dir, so that dir links the tree's own `priv` and `deps`.
  defp link_tree_roots(tree_dir, path) do
    for entry <- ~w(priv deps),
        File.exists?(Path.join(path, entry)),
        not lexists?(Path.join(tree_dir, entry)),
        do: Raw.symlink(:workfile, Path.join(path, entry), Path.join(tree_dir, entry))

    :ok
  end

  @doc """
  Node-local root for per-tree build outputs, or nil when the host has none. Follows the PE_LOCAL switch in
  scripts/build-env.sh: PE_BUILD_LOCAL=off gives nil; PE_BUILD_LOCAL=<dir> uses `trees/` beside that dir; unset uses
  `/nvme1/<user>/polianka-build/trees` when /nvme1/<user> exists and is writable.
  """
  def tree_build_root do
    case build_root_path() do
      nil -> nil
      root -> ensure_dir(root)
    end
  end

  @doc "The build root path of tree_build_root/0, without creating it (nil when the host has none)."
  def build_root_path do
    case System.get_env("PE_BUILD_LOCAL") do
      "off" ->
        nil

      dir when is_binary(dir) and dir != "" ->
        Path.join(Path.dirname(Path.expand(dir)), "trees")

      _ ->
        case System.get_env("USER") || System.get_env("LOGNAME") do
          user when is_binary(user) and user != "" ->
            base = "/nvme1/" <> user
            if File.dir?(base), do: Path.join(base, "polianka-build/trees"), else: nil

          _ ->
            nil
        end
    end
  end

  defp ensure_dir(d), do: if(File.mkdir_p(d) == :ok, do: d, else: nil)
  defp lexists?(p), do: match?({:ok, _}, File.lstat(p))
  defp nonempty_dir?(d), do: match?({:ok, [_ | _]}, File.ls(d))

  # ------------------------------------------------------------------ remove

  @doc false
  def remove(ctx, name, force, node, _reason, only \\ nil) do
    w = Trees.must(ctx, name, only)
    exists = File.exists?(w["path"])
    dirty = if exists, do: Changes.dirty_files(w["path"]), else: []
    repo = Trees.repo_of(ctx, w)

    if dirty != [] and not force do
      %{removed: false, dirty: true, files: dirty}
    else
      case delete_tree(repo, w, dirty, exists) do
        :ok ->
          Util.safe(fn -> Polianka.Worktrees.Dirty.forget(w["path"]) end)

          deleted =
            branch_safe_to_delete?(repo, w) and match?({:ok, 0, _}, Git.code(repo, ["branch", "-D", w["branch"]]))

          Polianka.Worktrees.forget_tree(repo, w["path"], if(deleted, do: w["branch"]))

          Trees.emit(
            ctx,
            node || w["owner"],
            Trees.payload(w, "removed", %{"dirty" => dirty != [], "branch_deleted" => deleted}),
            "worktree #{name} removed#{if dirty != [], do: " (uncommitted work discarded)", else: ""}"
          )

          %{removed: true, branch_deleted: deleted, dirty: dirty != []}

        {:error, reason} ->
          # the tree is still there (or its admin entry is): read git again so the list shows what is really on disk
          Polianka.Worktrees.refresh_trees(repo)
          Logger.warning("worktree #{name} not deleted: #{reason}")
          %{removed: false, dirty: dirty != [], delete_error: reason}
      end
    end
  end

  defp delete_tree(repo, w, dirty, true), do: trash_tree(repo, w, dirty)

  defp delete_tree(repo, _w, _dirty, false), do: prune_ok(repo)

  # the tree is moved into .trash and deleted in the background; if the move fails, git removes it. Returns :ok, or
  # {:error, reason} when the tree or its admin entry is still there: the caller reports it, it does not retry
  defp trash_tree(repo, w, dirty) do
    trash = Path.join(Path.dirname(w["path"]), ".trash")
    dest = Path.join(trash, "#{w["name"]}-#{System.unique_integer([:positive])}")
    File.mkdir_p(trash)

    case Raw.rename(:workfile, w["path"], dest) do
      :ok ->
        discard(dest)
        prune_ok(repo)

      _ ->
        case Git.run(repo, ["worktree", "remove"] ++ if(dirty != [], do: ["--force"], else: []) ++ [w["path"]],
               timeout: @remove_ms
             ) do
          {:ok, _} ->
            :ok

          {:error, e} ->
            File.rm_rf(w["path"])
            finish_delete(repo, w["path"], "git worktree remove failed (#{reason_of(e)})")
        end
    end
  end

  # after the files are gone the admin entry must go too: a tree still on disk, or an entry git keeps, is an error
  defp finish_delete(repo, path, detail) do
    if File.exists?(path), do: {:error, "could not delete #{path}: #{detail}"}, else: prune_ok(repo)
  end

  defp prune_ok(repo) do
    case Git.run(repo, ["worktree", "prune"]) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, "git worktree prune failed: #{reason_of(e)}"}
    end
  end

  defp reason_of({:exit, code, out}), do: "exit #{code}: #{Util.first_lines(out, 2)}"
  defp reason_of(e), do: inspect(e)

  defp branch_safe_to_delete?(repo, w) do
    case Git.code(repo, ["rev-parse", "--verify", "-q", "refs/heads/#{w["branch"]}"]) do
      {:ok, 0, o} ->
        (h = String.trim(o)) == w["base_commit"] or Util.ancestor?(repo, h, Trees.main_branch(repo) || "HEAD")

      _ ->
        false
    end
  end

  defp discard(dir) do
    Polianka.Bg.start("worktree discard #{dir}", fn ->
      case System.cmd("rm", ["-rf", "--", dir], stderr_to_stdout: true, env: Polianka.SafeEnv.env()) do
        {_, 0} -> :ok
        {out, st} -> Logger.warning("worktree discard #{dir}: rm exited #{st}: #{String.trim(out)}")
      end
    end)
  end
end
