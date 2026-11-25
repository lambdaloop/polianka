defmodule Polianka.Tools.Worktree do
  @moduledoc """
  `hub_worktree` and `hub_git` on the edge: a port of TS `ext/src/build/worktree.ts`
  (WorktreeManager), `ext/src/build/hubgit.ts` (HubGit) and the tool cases in
  `ext/src/runtime/root.ts:4680-4695,4838-4906`.

  Layout (as in TS): the root folder `root` holds `dev/`; worktrees live in
  `<repo>/dev/worktrees/<name>` (in the repo it belongs to) on branch `polianka/wt/<topic>/<name>`; the trees are read from git
  (no registry file; an old `worktrees.json` only gives older trees their owner line), merges are logged to
  `merges.jsonl` next to it, and land/merge hold the lock dir `<root>/dev/.land.lock`.

  `create` takes a ready spare from `Polianka.Worktrees` (the spare pool; ~0.3 s) when the
  base is the main tip, and otherwise falls back to `worktree add --no-checkout` + a
  parallel checkout, exactly like TS.

  ctx keys used (all optional except `:session_id`, `:topic`): `:cwd`, `:role`,
  `:wt_root` (root folder; default the parent of the cwd's main checkout), `:root_sid`,
  `:lineage` (ancestor session ids), `:descendant?` (`fn owner_sid -> bool end`),
  `:emit` (`fn type, sid, payload, takeaway end`), `:owner_pid` (pool lease owner),
  `:on_landed` (`fn info -> any end`).
  """
  alias Polianka.Worktrees.{Dirty, Git, State}
  require Logger

  @purposes ~w(experiment suggestion fix)
  @strategies ~w(ff merge rebase squash)
  @diff_cap 200 * 1024
  @dep_links ["node_modules", "ext/node_modules", "e2e/node_modules", "hub/.pixi", "deps", ".pixi"]
  @parallel ["-c", "checkout.workers=32", "-c", "checkout.thresholdForParallelism=64"]
  @git_ro ~w(log diff show status rev-parse ls-files ls-tree blame grep describe shortlog reflog cat-file
             rev-list merge-base name-rev show-ref for-each-ref whatchanged count-objects check-ignore version)
  @max_out 24_000
  # Config forced on every read: no fsmonitor/pager/hook/external-diff commands from repo config.
  @git_safe_cfg ["-c", "core.fsmonitor=false", "-c", "core.pager=cat", "-c", "core.hooksPath=/dev/null",
                 "-c", "core.sshCommand=false", "-c", "protocol.allow=never"]
  @git_safe_env [{"GIT_OPTIONAL_LOCKS", "0"}, {"GIT_PAGER", "cat"}, {"PAGER", "cat"}, {"GIT_CONFIG_NOSYSTEM", "1"},
                 {"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_EXTERNAL_DIFF", nil}, {"GIT_TERMINAL_PROMPT", "0"},
                 {"GIT_ASKPASS", "false"}, {"SSH_ASKPASS", "false"}, {"GIT_SSH_COMMAND", "false"}, {"GIT_EDITOR", "false"},
                 {"GIT_DIR", nil}, {"GIT_WORK_TREE", nil}, {"GIT_CONFIG_PARAMETERS", nil}, {"GIT_CONFIG_COUNT", nil}]
  # Options that run commands, write files, read outside the repo or contact remotes, on any subcommand.
  @git_bad_opt ~r/^(--output|--ext-diff|--textconv|--filters|--upload-pack|--receive-pack|--exec|--open-files-in-pager|-O.*|--no-index|--paginate|--config-env|--git-dir|--work-tree|--namespace|--super-prefix|--exec-path|--remote|--contents|--ignore-revs-file)(=.*)?$/

  @long 600_000

  defmodule Fail do
    defexception [:code, :message]
  end

  @doc "The `ctx.worktree` callback: `{:ok, text} | {:error, text}`."
  def tool(ctx, args) do
    case run(ctx, args) do
      {:ok, %{"text" => t}} -> {:ok, t}
      e -> e
    end
  end

  @doc "`{:ok, %{\"text\" => t, \"details\" => d}} | {:error, \"code: message\"}`."
  def run(ctx, args) do
    args = args || %{}
    {text, details} = if args["git"], do: hub_git(ctx, Map.delete(args, "git")), else: hub_worktree(ctx, args)
    {:ok, %{"text" => text, "details" => details}}
  rescue
    e in Fail -> {:error, "#{e.code}: #{e.message}"}
    e -> {:error, "internal: #{Exception.message(e)}"}
  catch
    k, e -> {:error, "internal: #{k} #{inspect(e, limit: 8)}"}
  end

  defp fail(code, msg), do: raise(Fail, code: code, message: msg)

  # ------------------------------------------------------------------ tool cases (root.ts)

  defp manager?(ctx), do: ctx[:role] in ["manager", "root"] or (ctx[:root_sid] != nil and ctx[:root_sid] == ctx.session_id)

  defp hub_git(ctx, args) do
    unless manager?(ctx), do: fail("refused", "hub_git is the manager's tool; sessions use hub_worktree")
    op = to_string(args["op"] || "read")

    case op do
      "read" -> {git_read(ctx, List.wrap(args["args"]) |> Enum.map(&to_string/1)), %{}}
      "apply" -> {git_apply(ctx, s(args["worktree"]), s(args["patch"])), %{}}
      "commit" ->
        w = git_must(ctx, s(args["worktree"]))
        r = commit(ctx, w["name"], args["message"], nil)
        {if(r.sha,
            do: "Committed #{short(r.sha)} on #{w["name"]} (#{r.diff_files} files, #{r.diff_lines} lines vs base). Next: hub_git{op:\"land\", worktree:\"#{w["name"]}\", tests:\"…\"}.",
            else: "Nothing to commit in #{w["name"]}."), %{}}
      "land" ->
        w = git_must(ctx, s(args["worktree"]))
        r = land(ctx, w["name"], args["tests"], args["check"], nil)
        {"Landed #{w["name"]} on #{r.main}: #{short(r.sha)} (#{r.commits} commit#{pl(r.commits)}, #{r.files} files, #{r.lines} lines). The worktree is removed. Deploy it: hub_action deploy #{short(r.sha)}.",
         %{"sha" => r.sha, "main" => r.main}}
      "merge" ->
        r = merge(ctx, %{from: s(args["from"]), into: s(args["into"]), strategy: args["strategy"], message: args["message"], tests: args["tests"], check: args["check"], repo: args["repo"], node: nil})
        if r.noop do
          {"#{r.into} already contains #{r.from}: nothing to merge (#{short(r.sha)}).", %{"sha" => r.sha, "noop" => true}}
        else
          where = if r.checked_out_at, do: " (checked out at #{r.checked_out_at}; fast-forwarded there, its edits kept)", else: ""
          next = if r.main, do: " It is on #{r.into}: deploy it with hub_action deploy #{short(r.sha)}.", else: ""
          {"Merged #{r.from} into #{r.into} (#{r.strategy}): #{short(r.before)} → #{short(r.sha)}, #{r.commits} commit#{pl(r.commits)}, #{r.files} files, #{r.lines} lines#{if r.checked, do: "; your check passed on the result", else: ""}#{where}.#{next}",
           %{"sha" => r.sha, "noop" => false}}
        end
      _ -> fail("invalid_args", "op: read|apply|commit|land|merge")
    end
  end

  defp hub_worktree(ctx, args) do
    sid = ctx.session_id

    case to_string(args["op"] || "list") do
      "create" ->
        cwd = ctx[:cwd] || File.cwd!()
        dir = if args["repo"], do: Path.expand(to_string(args["repo"]), cwd), else: cwd
        w = create(ctx, %{name: s(args["name"]), base: args["base"], purpose: args["purpose"], owner: sid, cwd: dir})
        path = w["path"]
        {"Worktree #{w["name"]} created at #{path} (repo #{w["repo"]}) on branch #{w["branch"]} (base #{short(w["base_commit"])}). It is writable now (no restart): cd #{path} and edit/test there; node_modules, deps and hub/.pixi are linked.#{if w["seeding"], do: " _build is being seeded from a prebuilt build in the background (a few seconds): wait until #{path}/_build/.polianka-seeding is gone before mix compile/test.", else: ""}#{based_text(w["based_on"])} Commit with hub_worktree{op:\"commit\", name:\"#{w["name"]}\", message}, and when tests pass hub_worktree{op:\"land\", name:\"#{w["name"]}\", tests:\"<what you ran>\"}.",
         w}

      "commit" ->
        name = s(args["name"])
        mine(ctx, name)
        r = commit(ctx, name, args["message"], sid)
        skip = if r.skipped == [], do: "", else: " Left out untracked tool dirs: #{Enum.join(r.skipped, ", ")}."
        {if(r.sha, do: "Committed #{short(r.sha)} on #{name} (#{r.diff_files} files, #{r.diff_lines} lines vs base).", else: "Nothing to commit in #{name}.") <> skip <> overlap_text(r.overlaps), smap(r)}

      "diff" ->
        r = diff(ctx, s(args["name"]), args["base"])
        {"#{r.files} files, #{r.lines} lines#{if r.truncated, do: " (truncated; full diff at #{r.path})", else: ""}\n#{r.text}",
         %{"files" => r.files, "lines" => r.lines, "truncated" => r.truncated, "path" => r.path}}

      "list" ->
        xs = list(ctx)
        text =
          if xs == [], do: "no worktrees",
            else: Enum.map_join(xs, "\n", fn w -> "#{w["name"]} [#{w["purpose"]}] #{w["branch"]} owner #{w["owner"] || "-"}#{if w["state"], do: " · #{w["state"]}", else: ""}#{if w["present"], do: "", else: " · missing"}" end)
        {text, %{"worktrees" => xs}}

      "land" ->
        name = s(args["name"])
        mine(ctx, name)
        r = land(ctx, name, args["tests"], args["check"], sid)
        if f = ctx[:on_landed], do: safe(fn -> f.(Map.merge(r, %{name: name, tests: args["tests"], node: sid})) end)
        {"Landed #{name} on #{r.main}: #{short(r.sha)} (#{r.commits} commit#{pl(r.commits)}, #{r.files} files, #{r.lines} lines)#{if r.checked, do: "; your check passed after the rebase", else: ""}. The worktree is removed. The manager deploys main (hub_action deploy #{short(r.sha)}); say it is landed in your report.",
         smap(r)}

      "adopt" ->
        r = adopt(ctx, %{name: s(args["name"]), purpose: args["purpose"], owner: sid, cwd: args["cwd"]})
        w = r.w
        {"Adopted the release checkout's uncommitted work into #{w["name"]} (a new tree at #{w["path"]} on #{w["branch"]}, base #{short(w["base_commit"])}): #{if r.tracked, do: "tracked diff applied", else: "no tracked diff"}, #{length(r.untracked)} untracked file#{pl(length(r.untracked))} copied. The release checkout is unchanged. Commit there with hub_worktree{op:\"commit\", name:\"#{w["name"]}\", message}.",
         w |> Map.put("untracked", r.untracked) |> Map.put("tracked", r.tracked)}

      "merge" ->
        into = s(args["into"] || args["name"])
        w = Enum.find(load(ctx), &(&1["name"] == into or &1["branch"] == into)) ||
              fail("refused", "into must be one of your worktrees (name or branch), e.g. hub_worktree{op:\"merge\", from:\"main\", into:\"<worktree>\"}; merging into main is hub_worktree{op:\"land\"}, other targets are the manager's hub_git merge")
        mine(ctx, w["name"])
        r = merge(ctx, %{from: s(args["from"]), into: w["name"], strategy: args["strategy"], message: args["message"], tests: args["tests"], check: args["check"], repo: nil, node: sid})
        if r.noop do
          {"#{w["name"]} already contains #{r.from}: nothing to merge.", smap(r)}
        else
          {"Merged #{r.from} into #{w["name"]} (#{r.strategy}): #{short(r.before)} → #{short(r.sha)}, #{r.commits} commit#{pl(r.commits)}, #{r.files} files, #{r.lines} lines#{if r.checked, do: "; your check passed on the result", else: ""}. Your worktree is updated#{if r.checked_out_at, do: "", else: " (ref only)"}; run your tests again, commit if needed, then land.",
           smap(r)}
        end

      "sweep" ->
        r = sweep(ctx)
        {r.text, %{"plan" => r.plan, "argv" => r.argv, "cwd" => r.cwd, "paths" => r.paths, "offered" => r.offered}}

      "remove" ->
        name = s(args["name"])
        mine(ctx, name)
        r = remove(ctx, name, false, sid, args["reason"])
        if r.removed do
          {"Worktree #{name} removed#{if r.branch_deleted, do: " (branch deleted)", else: " (branch kept)"}.", smap(r)}
        else
          {"Worktree #{name} has uncommitted work (#{Enum.join(Enum.take(r.files, 4), ", ")}); it was not removed. Commit what you want to keep (hub_worktree commit), or ask Lili to confirm deleting it.",
           %{"removed" => false, "dirty" => true, "files" => r.files}}
        end

      _ ->
        fail("invalid_args", "op: create|commit|diff|list|land|merge|remove")
    end
  end

  defp mine(ctx, name) do
    w = must(ctx, name)
    o = w["owner"]
    ok = manager?(ctx) or o in [nil, ctx.session_id] or o in List.wrap(ctx[:lineage]) or
           (is_function(ctx[:descendant?], 1) and ctx.descendant?.(o) == true)
    unless ok, do: fail("refused", "worktree #{name} belongs to #{o}")
    w
  end

  # ------------------------------------------------------------------ paths and registry

  @doc false
  def root(ctx) do
    ctx[:wt_root] || Polianka.Config.get(:worktree_root) ||
      case main_checkout(ctx[:cwd] || File.cwd!()) do
        nil -> ctx[:cwd] || File.cwd!()
        top -> Path.dirname(top)
      end
  end

  defp dev(ctx), do: Path.join(root(ctx), "dev")
  # worktrees live in the repo they belong to: <repo>/dev/worktrees/<name>
  @doc false
  def wt_dir(repo), do: Path.join([repo, "dev", "worktrees"])
  defp topic_dir(ctx), do: Path.join([dev(ctx), "topics", ctx.topic])
  defp legacy_file(ctx), do: Path.join(topic_dir(ctx), "worktrees.json")
  defp branch_of(ctx, name), do: "polianka/wt/#{ctx.topic}/#{name}"

  @doc """
  The topic's trees, derived from git (there is no registry file). Each known repo's tree list (its cache when a
  Repo runs for it, else one `git worktree list`) keeps the `polianka/wt/<topic>/` branches. Owner lines (session,
  purpose, created) come from each tree's admin folder; `landed` says its branch is merged into main. String keys.
  """
  def load(ctx) do
    prefix = "polianka/wt/#{ctx.topic}/"
    legacy = legacy_entries(ctx)

    Enum.flat_map(known_repos(ctx), fn repo ->
      owners = owner_files(repo)
      merged = merged_branches(repo)

      for t <- trees_of(repo), String.starts_with?(t.branch || "", prefix) do
        name = String.replace_prefix(t.branch, prefix, "")
        info = owner_of(ctx, legacy, name, t.path, Map.get(owners, real(t.path)) || %{})

        %{"name" => name, "path" => t.path, "branch" => t.branch, "repo" => repo, "owner" => info["session"],
          "purpose" => info["purpose"], "created_at" => info["created"], "base_commit" => nil,
          "landed" => MapSet.member?(merged, t.branch), "prunable" => t.prunable}
      end
    end)
  end

  # a tree made before owner lines has none: give it the owner its old registry entry names, once
  defp owner_of(ctx, legacy, name, path, info) do
    e = Map.get(legacy, name)

    if info["session"] == nil and e != nil and real(e["path"] || "") == real(path) do
      sid = e["owner"] || "unknown"
      _ = Git.write_owner(path, sid, ctx.topic, %{"purpose" => e["purpose"], "created" => e["created_at"]})
      %{"session" => sid, "topic" => ctx.topic, "purpose" => e["purpose"], "created" => e["created_at"]}
    else
      info
    end
  end

  # the old per-topic registry, read only for the owner migration above
  defp legacy_entries(ctx) do
    with {:ok, b} <- File.read(legacy_file(ctx)), {:ok, j} <- JSON.decode(b) do
      list =
        case j do
          l when is_list(l) -> l
          %{"worktrees" => l} when is_list(l) -> l
          _ -> []
        end

      Map.new(list, &{&1["name"], &1})
    else
      _ -> %{}
    end
  end

  # the admin folders of a repo's linked trees: tree path => owner map (file reads only, no git call per tree)
  defp owner_files(repo) do
    dir = Path.join([repo, ".git", "worktrees"])

    case File.ls(dir) do
      {:ok, names} -> names |> Enum.map(&admin_owner(Path.join(dir, &1))) |> Enum.reject(&is_nil/1) |> Map.new()
      _ -> %{}
    end
  end

  defp admin_owner(gd) do
    case File.read(Path.join(gd, "gitdir")) do
      {:ok, g} ->
        info =
          case File.read(Path.join(gd, "polianka-owner")) do
            {:ok, body} -> Git.parse_owner(body)
            _ -> %{}
          end

        {real(Path.dirname(String.trim(g))), info}

      _ ->
        nil
    end
  end

  # the polianka/wt branches already merged into the repo's main branch: one for-each-ref per repo
  defp merged_branches(repo) do
    with m when is_binary(m) <- main_branch(repo),
         {:ok, o} <-
           Git.run(repo, ["for-each-ref", "--merged=refs/heads/#{m}", "--format=%(refname:short)", "refs/heads/polianka/wt/"],
             timeout: 30_000) do
      MapSet.new(String.split(o, "\n", trim: true))
    else
      _ -> MapSet.new()
    end
  end

  # the trees of a repo: the cached list when its Repo runs, else one git worktree list
  defp trees_of(repo) do
    case Polianka.Worktrees.cached_trees(repo) do
      nil -> git_trees(repo)
      list -> list
    end
  end

  defp git_trees(repo) do
    case Git.run(repo, ["worktree", "list", "--porcelain"], timeout: 60_000) do
      {:ok, o} -> Git.parse_worktrees(o)
      _ -> []
    end
  end

  defp get(ctx, name), do: Enum.find(load(ctx), &(&1["name"] == name))

  defp must(ctx, name), do: with_base(get(ctx, name)) || not_found(ctx, name)

  defp git_must(ctx, name), do: (name != "" && with_base(get(ctx, name))) || not_found(ctx, name, " hub_git never writes main.")

  # the fork point of a tree: its base at create, or the merge-base with main for a tree found in git
  defp with_base(nil), do: nil

  defp with_base(w),
    do: Map.put(w, "base_commit", w["base_commit"] || merge_base(w["repo"], w["path"], main_ref(w["repo"])))

  defp main_ref(repo) do
    case main_branch(repo) do
      nil -> "HEAD"
      m -> "refs/heads/" <> m
    end
  end

  defp not_found(ctx, name, extra \\ "") do
    named = for w <- load(ctx), do: if(w["landed"], do: "#{w["name"]} (landed)", else: w["name"])
    have = if named == [], do: "none", else: Enum.join(named, ", ")
    hint = if Enum.any?(named, &String.ends_with?(&1, "(landed)")), do: " (landed = its branch is merged into main)", else: ""
    shown = if name == "", do: "(none)", else: name

    fail("not_found", "no worktree named #{shown} in this topic. Trees here: #{have}#{hint}.#{extra} " <>
      "List them with hub_worktree{op:\"list\"}; make one with hub_worktree{op:\"create\"}.")
  end

  defp repo_of(ctx, w), do: w["repo"] || main_checkout(root(ctx)) || root(ctx)

  defp payload(w, op, extra \\ %{}) do
    Map.merge(%{"op" => op, "name" => w["name"], "path" => w["path"], "branch" => w["branch"], "base_commit" => w["base_commit"],
      "node" => w["owner"], "purpose" => w["purpose"], "diff_lines" => w["diff_lines"] || 0, "diff_files" => w["diff_files"] || 0}, extra)
  end

  defp emit(ctx, sid, payload, takeaway) do
    if f = ctx[:emit], do: safe(fn -> f.("worktree.changed", sid, payload, takeaway) end)
  end

  # ------------------------------------------------------------------ repo resolution

  # the main checkout of the repo containing `dir` (a worktree resolves to its main checkout,
  # so the spare pool, keyed by the main checkout, is shared)
  defp main_checkout(dir) do
    case Git.run(dir, ["rev-parse", "--path-format=absolute", "--git-common-dir"], timeout: 10_000) do
      {:ok, out} ->
        cd = String.trim(out)
        if Path.basename(cd) == ".git", do: Path.dirname(cd), else: toplevel(dir)
      _ -> nil
    end
  end

  defp toplevel(dir) do
    case Git.run(dir, ["rev-parse", "--show-toplevel"], timeout: 10_000) do
      {:ok, out} -> String.trim(out)
      _ -> nil
    end
  end

  defp real(p), do: p |> Path.expand() |> realpath()

  defp realpath(p) do
    case System.cmd("realpath", ["-m", p], stderr_to_stdout: true) do
      {o, 0} -> String.trim(o)
      _ -> p
    end
  rescue
    _ -> p
  end

  defp resolve_repo(ctx, dir) do
    root = real(root(ctx))
    from = Path.expand(dir || root(ctx), root(ctx))
    unless File.dir?(from), do: fail("bad_repo", "#{from} is not a directory")
    roots = [root | Enum.map(project_roots(ctx), &real/1)]
    inside = fn p -> Enum.any?(roots, fn r -> p == r or String.starts_with?(p, r <> "/") end) end
    unless inside.(real(from)), do: fail("bad_repo", "#{from} is outside the root folder (#{root}) and the topic's approved project roots")
    top = main_checkout(from) || fail("not_a_git_repo", "#{from} is not inside a git repo; worktrees need one. Run from the repo's folder or pass repo:<dir inside the repo>")
    unless inside.(real(top)), do: fail("bad_repo", "the git repo of #{from} is #{top}, outside the root folder (#{root}) and the topic's approved project roots")
    top
  end

  # option C: a sibling repo inside one of the topic's approved project roots is fine too
  # (ctx :project_roots, else the edge projection written when Lili approves a root)
  @doc false
  def project_roots(ctx) do
    case ctx[:project_roots] do
      l when is_list(l) -> l
      _ -> if is_binary(ctx[:topic]), do: Polianka.ProjectRoots.for_topic(ctx.topic), else: []
    end
  rescue
    _ -> []
  end

  # ------------------------------------------------------------------ create

  @doc false
  def create(ctx, a) do
    name = a.name
    unless slug?(name, 48), do: fail("bad_name", "name: a slug (a-z, 0-9, . _ -), at most 48 chars")
    purpose = a[:purpose] || "experiment"
    unless purpose in @purposes, do: fail("bad_purpose", "purpose: one of #{Enum.join(@purposes, ", ")}")
    repo = resolve_repo(ctx, a[:cwd])
    path = Path.join(wt_dir(repo), name)
    branch = branch_of(ctx, name)
    # idempotent: a tree left on disk by an earlier create that died before registering
    # (same path, on this topic's branch for the name) is adopted, not refused
    adopt = File.exists?(path) and tree_branch(path) == branch
    if not adopt and get(ctx, name), do: fail("exists", "worktree #{name} already exists (hub_worktree{op:\"list\"})")
    if File.exists?(path) and not adopt, do: fail("exists", "#{path} already exists on disk")
    if not adopt and branch_exists?(repo, branch),
      do: fail("branch_exists", "branch #{branch} already exists: pick another name (hub_worktree{op:\"list\"} shows the trees)")
    b = a[:base] || default_base(repo)
    base =
      case Git.run(repo, ["rev-parse", "--verify", b <> "^{commit}"], timeout: 10_000) do
        {:ok, o} -> String.trim(o)
        {:error, e} -> fail("bad_base", "base #{b} is not a commit: #{detail(e)}")
      end
    base = if adopt, do: merge_base(repo, path, base), else: base
    based = based_on_tree(ctx, repo, b)
    File.mkdir_p!(wt_dir(repo))
    from_spare =
      if adopt do
        false
      else
        try do
          add_tree(ctx, repo, path, branch, base)
        rescue
          e in Fail -> reraise e, __STACKTRACE__
          e -> fail("git_failed", "creating the worktree failed: #{Exception.message(e)}")
        catch
          k, e -> fail("git_failed", "creating the worktree failed: #{k} #{inspect(e, limit: 8)}")
        end
      end
    created = DateTime.utc_now() |> DateTime.to_iso8601()
    w = %{"name" => name, "path" => path, "branch" => branch, "base_commit" => base, "owner" => a[:owner], "purpose" => purpose,
      "created_at" => created, "repo" => repo, "last_commit" => nil, "suggestion" => nil, "diff_lines" => 0, "diff_files" => 0}
    link_deps(repo, path)
    _ = Git.write_owner(path, ctx[:session_id], ctx[:topic], %{"purpose" => purpose, "created" => created})
    Polianka.Worktrees.refresh_trees(repo)
    local = localize_build_dirs(ctx, repo, path, name)
    seeding = seed_build(repo, path)
    emit(ctx, w["owner"], payload(w, "created"), "worktree #{name} created (#{purpose})")
    w |> Map.put("from_spare", from_spare) |> Map.put("seeding", seeding) |> Map.put("local_build", local)
      |> Map.put("based_on", based)
  end

  # the default base is the main branch tip (rule 2), not the checkout's HEAD
  defp default_base(repo) do
    case main_branch(repo) do
      nil -> "HEAD"
      m -> "refs/heads/" <> m
    end
  end

  defp branch_exists?(repo, branch) do
    match?({:ok, _}, Git.run(repo, ["show-ref", "--verify", "--quiet", "refs/heads/" <> branch], timeout: 10_000))
  end

  defp tree_branch(path) do
    case Git.run(path, ["rev-parse", "--abbrev-ref", "HEAD"], timeout: 10_000) do
      {:ok, o} -> String.trim(o)
      _ -> nil
    end
  end

  defp merge_base(repo, path, base) do
    case Git.run(repo, ["merge-base", base, tree_head(path) || base], timeout: 10_000) do
      {:ok, o} -> String.trim(o)
      _ -> base
    end
  end

  defp tree_head(path) do
    case Git.run(path, ["rev-parse", "HEAD"], timeout: 10_000) do
      {:ok, o} -> String.trim(o)
      _ -> nil
    end
  end

  # the spare pool first (a `worktree move` + `git branch`, no checkout); git directly when
  # the pool is not running, has no main branch, or fails
  defp add_tree(ctx, repo, path, branch, base) do
    pool =
      try do
        owner = ctx[:owner_pid] || Process.whereis(Polianka.Worktrees) || self()
        case Polianka.Worktrees.spawn(repo, path, branch, base: base, owner: owner) do
          {:ok, %{path: _} = i} -> {:ok, i}
          {:pending, h} -> Polianka.Worktrees.await(repo, h, @long)
          {:ok, h} -> Polianka.Worktrees.await(repo, h, @long)
          e -> e
        end
      rescue
        e -> {:error, e}
      catch
        _, e -> {:error, e}
      end

    case pool do
      {:ok, %{path: _} = i} -> Map.get(i, :from_spare, false)
      _ ->
        if File.exists?(path) and not File.exists?(Path.join(path, ".git")), do: File.rm_rf(path)
        with {:ok, _} <- Git.run(repo, ["worktree", "add", "-q", "--no-checkout", "-b", branch, path, base], timeout: @long),
             {:ok, _} <- Git.run(path, @parallel ++ ["checkout", "-q", "-f"], timeout: @long) do
          false
        else
          {:error, e} -> fail("git_failed", "git worktree add failed: #{detail(e)}")
        end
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

  defp ls_dir(d), do: (case File.ls(d) do {:ok, l} -> l; _ -> [] end)
  defp mtime(d), do: (case File.stat(d, time: :posix) do {:ok, s} -> s.mtime; _ -> 0 end)

  @doc """
  Seed a mix worktree's `_build` (when absent or empty) from `build_source/1` in a background task (a private copy,
  `cp -a --reflink=auto`, 16 libs at a time: ~7 s on NFS for this hub). While it runs
  `<wt>/_build/.polianka-seeding` exists; when done `.polianka-seeded` holds the source and ms.
  `deps` stays a link (copying it costs 80+ s; mix compiles deps into `_build`, not `deps`).
  Returns true when seeding started.
  """
  def seed_build(repo, path) do
    src = File.exists?(Path.join(repo, "mix.exs")) and not nonempty_dir?(Path.join(path, "_build")) and build_source(repo)
    if src do
      dst = Path.join(path, "_build")
      File.mkdir_p!(dst)
      File.write!(Path.join(dst, ".polianka-seeding"), src)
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
      for env <- ls_dir(src), env in ~w(dev test), File.dir?(Path.join([src, env, "lib"])),
          lib <- ls_dir(Path.join([src, env, "lib"])), do: {env, lib}
    for env <- Enum.uniq(Enum.map(jobs, &elem(&1, 0))), do: File.mkdir_p(Path.join([dst, env, "lib"]))
    jobs
    |> Task.async_stream(fn {env, lib} ->
      System.cmd("cp", ["-a", "--reflink=auto", Path.join([src, env, "lib", lib]), Path.join([dst, env, "lib"])], stderr_to_stdout: true)
    end, max_concurrency: 16, timeout: :infinity)
    |> Stream.run()
    ms = System.monotonic_time(:millisecond) - t0
    File.write(Path.join(dst, ".polianka-seeded"), "#{src} #{ms} ms\n")
    File.rm(Path.join(dst, ".polianka-seeding"))
    Logger.info("worktree: seeded #{dst} from #{src} in #{ms} ms")
    ms
  rescue
    e ->
      File.rm(Path.join(dst, ".polianka-seeding"))
      Logger.warning("worktree: seeding #{dst} failed: #{Exception.message(e)}")
      0
  end

  # a fresh worktree has no dependencies: link them from the checkout and exclude the links
  defp link_deps(repo, path) do
    linked =
      for rel <- @dep_links, src = Path.join(repo, rel), dst = Path.join(path, rel),
          File.exists?(src), not File.exists?(dst), File.dir?(Path.dirname(dst)),
          File.ln_s(src, dst) == :ok, do: rel

    exclude_links(repo, linked)
    linked
  end

  # the links stay out of `git status` and commits: one line each in the checkout's info/exclude
  defp exclude_links(_repo, []), do: :ok

  defp exclude_links(repo, linked) do
    case Git.run(repo, ["rev-parse", "--git-path", "info/exclude"], timeout: 10_000) do
      {:ok, o} ->
        f = Path.expand(String.trim(o), repo)
        cur = case File.read(f) do {:ok, c} -> c; _ -> "" end
        have = cur |> String.split("\n") |> Enum.map(&String.trim/1) |> MapSet.new()
        add = linked |> Enum.map(&("/" <> &1)) |> Enum.reject(&MapSet.member?(have, &1))
        if add != [] do
          File.mkdir_p(Path.dirname(f))
          sep = if cur != "" and not String.ends_with?(cur, "\n"), do: "\n", else: ""
          File.write(f, "#{sep}# polianka: worktree links\n#{Enum.join(add, "\n")}\n", [:append])
        end
      _ -> :ok
    end
  end

  # Per-tree build outputs on node-local disk: the tree's `_build` (mix) and `target` (cargo) are symlinks to
  # <tree_build_root>/<repo>/<topic>/<tree>/<dir>, so the build's many small files stay off NFS. Removing the tree
  # removes only the symlink. Returns the local dirs made ([] when the host has no node-local disk).
  defp localize_build_dirs(ctx, repo, path, name) do
    dirs = for {dir, marker} <- [{"_build", "mix.exs"}, {"target", "Cargo.toml"}], File.exists?(Path.join(repo, marker)), do: dir
    root = if dirs != [], do: tree_build_root()
    local =
      if root do
        for dir <- dirs, link = Path.join(path, dir), not lexists?(link),
            target = Path.join([root, Path.basename(repo), ctx.topic, name, dir]),
            File.mkdir_p(target) == :ok, File.ln_s(target, link) == :ok, do: {dir, target}
      else
        []
      end
    exclude_links(repo, Enum.map(local, &elem(&1, 0)))
    Enum.map(local, &elem(&1, 1))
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
      "off" -> nil
      dir when is_binary(dir) and dir != "" -> Path.join(Path.dirname(Path.expand(dir)), "trees")
      _ ->
        case System.get_env("USER") || System.get_env("LOGNAME") do
          user when is_binary(user) and user != "" ->
            base = "/nvme1/" <> user
            if File.dir?(base), do: Path.join(base, "polianka-build/trees"), else: nil
          _ -> nil
        end
    end
  end

  defp ensure_dir(d), do: if(File.mkdir_p(d) == :ok, do: d, else: nil)
  defp lexists?(p), do: match?({:ok, _}, File.lstat(p))
  defp nonempty_dir?(d), do: match?({:ok, [_ | _]}, File.ls(d))

  # ------------------------------------------------------------------ commit / diff / list

  @doc false
  def commit(ctx, name, message, node) do
    w = must(ctx, name)
    msg = case String.trim(to_string(message || "")) do "" -> "Save work in progress"; m -> m end
    skipped = untracked_tool_dirs(w["path"])
    gitok!(w["path"], ["add", "-A", "--", "." | Enum.map(skipped, &":(exclude,literal,top)#{&1}")], "git_failed")

    case Git.code(w["path"], ["diff", "--cached", "--quiet"]) do
      {:ok, 0, _} ->
        st = stats(w, nil)
        %{sha: nil, diff_lines: st.lines, diff_files: st.files, nothing: true, skipped: skipped, overlaps: []}

      _ ->
        case Git.run(w["path"], ["commit", "-q", "--no-verify", "-m", msg], timeout: 120_000) do
          {:ok, _} -> :ok
          {:error, e} -> fail("commit_failed", "git commit failed in #{name}: #{detail(e)}")
        end
        sha = gitok!(w["path"], ["rev-parse", "HEAD"])
        s = shortstat(w["path"], [w["base_commit"], "HEAD"])
        ent = Map.merge(w, %{"last_commit" => sha, "diff_lines" => s.ins + s.del, "diff_files" => s.files})
        safe(fn -> Polianka.Worktrees.Dirty.refresh(w["path"]) end)
        emit(ctx, node || w["owner"], payload(ent, "committed", %{"sha" => sha}), "worktree #{name} committed #{String.slice(sha, 0, 8)}")
        %{sha: sha, diff_lines: ent["diff_lines"], diff_files: ent["diff_files"], skipped: skipped,
          overlaps: overlaps(ctx, repo_of(ctx, w), w["branch"])}
    end
  end

  # untracked tool state never goes into a commit: an untracked dir named in @commit_skip
  # (by basename, or by repo-relative path for entries with a slash) or any untracked dot-dir,
  # at any depth below an untracked dir too. Tracked files in such dirs are committed as usual.
  @commit_skip ~w(.mixhome .mix .hex .cache .pixi .elixir_ls .venv .npm node_modules _build _build_lead deps
                  __pycache__ var/build var/mix var/hex var/wt)
  @doc false
  def commit_skip, do: @commit_skip

  @doc "Untracked dirs (and dep symlinks) of a worktree that commit leaves out (repo-relative, no trailing slash)."
  def untracked_tool_dirs(path) do
    case Git.run(path, ["ls-files", "-z", "--others", "--exclude-standard", "--directory"], timeout: 120_000) do
      {:ok, o} ->
        for e <- String.split(o, <<0>>, trim: true), p = String.trim_trailing(e, "/"), x <- skip_walk(path, p, String.ends_with?(e, "/"), 0), do: x
      _ -> []
    end
  end

  defp skip_walk(root, rel, dir?, depth) do
    base = Path.basename(rel)
    cond do
      base in @commit_skip or rel in @commit_skip -> [rel]
      dir? and String.starts_with?(base, ".") -> [rel]
      dir? and depth < 6 ->
        case File.ls(Path.join(root, rel)) do
          {:ok, l} ->
            for c <- Enum.sort(l), r = Path.join(rel, c), a = Path.join(root, r),
                match?({:ok, %{type: :directory}}, File.lstat(a)), x <- skip_walk(root, r, true, depth + 1), do: x
          _ -> []
        end
      true -> []
    end
  end

  @doc """
  The git paths a session must write to commit, reset or amend in the linked worktrees of
  `repo` (`<repo>/dev/worktrees/*`): `.git/worktrees` (each worktree's HEAD, index,
  ORIG_HEAD, logs), `.git/objects` (new objects), and the worktree branches' ref and reflog
  dirs (`refs/heads/polianka/wt/<topic>`, `logs/refs/heads/polianka/wt/<topic>`; all topics
  when `topic` is nil). Hooks, config, packed-refs and other refs stay read-only.
  """
  def git_write_dirs(repo, topic) do
    g = Path.join(repo, ".git")
    if File.dir?(g) do
      wt = Path.join(["polianka", "wt" | if(is_binary(topic) and topic != "", do: [topic], else: [])])
      [Path.join(g, "worktrees"), Path.join(g, "objects"), Path.join([g, "refs", "heads", wt]), Path.join([g, "logs", "refs", "heads", wt])]
    else
      []
    end
  end

  # git with a throwaway index that has the whole working tree staged (untracked included)
  defp with_full_index(w, fun) do
    idx = gitok!(w["path"], ["rev-parse", "--git-path", "index"]) |> Path.expand(w["path"])
    tmp = Path.join(System.tmp_dir!(), "pk-wt-index-#{System.unique_integer([:positive])}")
    try do
      if File.exists?(idx), do: File.cp!(idx, tmp)
      env = [{"GIT_INDEX_FILE", tmp}]
      case Git.run(w["path"], ["add", "-A"], env: env, timeout: 120_000) do
        {:ok, _} -> fun.(env)
        {:error, e} -> fail("git_failed", detail(e))
      end
    after
      File.rm(tmp)
    end
  end

  defp stats(w, base) do
    with_full_index(w, fn env ->
      {:ok, o} = Git.run(w["path"], ["diff", "--cached", "--shortstat", base || w["base_commit"]], env: env, timeout: 120_000)
      s = parse_shortstat(o)
      %{lines: s.ins + s.del, files: s.files}
    end)
  end

  @doc false
  def diff(ctx, name, base) do
    w = must(ctx, name)
    text = with_full_index(w, fn env ->
      case Git.run(w["path"], ["diff", "--cached", "--binary", base || w["base_commit"]], env: env, timeout: 120_000) do
        {:ok, o} -> o
        {:error, e} -> fail("git_failed", detail(e))
      end
    end)
    st = stats(w, base)
    bytes = byte_size(text)
    if bytes <= @diff_cap do
      %{text: text, bytes: bytes, truncated: false, path: nil, lines: st.lines, files: st.files}
    else
      out = Path.join([dev(ctx), "sessions", to_string(w["owner"] || "root"), "wt-#{w["name"]}.diff"])
      File.mkdir_p!(Path.dirname(out))
      File.write!(out, text)
      %{text: binary_part(text, 0, 8000) <> "\n… (#{bytes} bytes; full diff in #{out})\n", bytes: bytes, truncated: true, path: out, lines: st.lines, files: st.files}
    end
  end

  @doc "Uncommitted paths (porcelain, incl. untracked) of a worktree path."
  def dirty_files(path, timeout \\ 60_000) do
    case Git.run(path, ["status", "--porcelain=v1", "-z", "--untracked-files=all"], timeout: timeout) do
      {:ok, o} -> parse_porcelain(String.split(o, <<0>>), [])
      _ -> []
    end
  end

  defp parse_porcelain([], acc), do: Enum.reverse(acc)
  defp parse_porcelain([e | rest], acc) when byte_size(e) < 4, do: parse_porcelain(rest, acc)
  defp parse_porcelain([<<x, _, _, f::binary>> | rest], acc) when x in [?R, ?C], do: parse_porcelain(Enum.drop(rest, 1), [f | acc])
  defp parse_porcelain([<<_, _, _, f::binary>> | rest], acc), do: parse_porcelain(rest, [f | acc])

  defp git_worktrees(repo) do
    case Git.run(repo, ["worktree", "list", "--porcelain"], timeout: 60_000) do
      {:ok, o} ->
        o
        |> String.split("\n")
        |> Enum.reduce([], fn
          "worktree " <> p, acc -> [%{path: p, branch: nil, head: nil, prunable: false} | acc]
          "branch " <> b, [c | acc] -> [%{c | branch: String.replace_prefix(b, "refs/heads/", "")} | acc]
          "HEAD " <> h, [c | acc] -> [%{c | head: h} | acc]
          "prunable" <> _, [c | acc] -> [%{c | prunable: true} | acc]
          _, acc -> acc
        end)
        |> Enum.reverse()
      _ -> []
    end
  end

  # hub_worktree list: the derived trees; present = the folder exists; dirty = the cached untracked-file scan
  # (Polianka.Worktrees.Dirty, one background scan per tree). No git status per tree in this call.
  @doc false
  def list(ctx) do
    own =
      Enum.map(load(ctx), fn w ->
        p = File.exists?(w["path"])
        w = Map.merge(w, %{"present" => p, "dirty" => p and dirty_cached?(w["path"])})
        Map.put(w, "state", State.state_of(w))
      end)

    own ++ Enum.flat_map(known_repos(ctx), &State.old_layout(&1, trees_of(&1)))
  end

  defp dirty_cached?(path) do
    match?({:ok, [_ | _], _}, Dirty.untracked(path))
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  # ------------------------------------------------------------------ land / merge

  # the main branch: git config polianka.main, else origin/HEAD, else a local main, else master.
  # Never the checked-out branch: the release checkout is detached (spec rule 1).
  defp main_branch(repo) do
    cfg = case Git.code(repo, ["config", "--get", "polianka.main"]) do {:ok, 0, o} -> String.trim(o); _ -> "" end
    head = case Git.code(repo, ["symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD"]) do
      {:ok, 0, o} -> o |> String.trim() |> String.replace_prefix("origin/", "")
      _ -> ""
    end
    Enum.find([cfg, head, "main", "master"], &(&1 != "" and branch_exists?(repo, &1)))
  end

  defp git_on_branch?(repo, main) do
    case Git.run(repo, ["symbolic-ref", "-q", "HEAD"]) do
      {:ok, o} -> String.trim(o) == "refs/heads/" <> main
      _ -> false
    end
  end

  defp host_name, do: (case :inet.gethostname() do {:ok, h} -> to_string(h); _ -> "" end)

  @doc false
  # worktree.ts landOwnerDead: the owner is a pid on this host that no longer exists. Unreadable or
  # foreign-host owners are not dead.
  def land_owner_dead?(lock) do
    with {:ok, s} <- File.read(Path.join(lock, "owner")),
         [pid | rest] <- String.split(String.trim(s)),
         true <- pid =~ ~r/^\d+$/,
         true <- Enum.at(rest, 1) in [nil, host_name()] do
      match?({_, n} when n != 0, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  defp with_land_lock(ctx, fun) do
    lock = Path.join(dev(ctx), ".land.lock")
    File.mkdir_p!(dev(ctx))
    take = fn ->
      case File.mkdir(lock) do
        :ok -> File.write(Path.join(lock, "owner"), "#{System.pid()} #{System.os_time(:millisecond)} #{host_name()}\n"); true
        _ -> false
      end
    end
    # racing lands: the second waits for the first (up to 3 min), then rebases on the new main and lands
    wait = fn wait, left ->
      if take.() do
        :ok
      else
        age = case File.stat(lock, time: :posix) do {:ok, st} -> System.os_time(:second) - st.mtime; _ -> 0 end
        if age > 600 or land_owner_dead?(lock) do
          File.rm_rf(lock)
          if take.(), do: :ok, else: :busy
        else
          if left <= 0, do: :busy, else: (Process.sleep(250); wait.(wait, left - 250))
        end
      end
    end
    if wait.(wait, 180_000) == :busy,
      do: fail("busy", "another land or merge is running; it waited 3 minutes. Retry in a minute.")
    try do
      fun.()
    after
      File.rm_rf(lock)
    end
  end

  defp run_check(cmd, dir, timeout \\ 120_000) do
    case MuonTrap.cmd("sh", ["-c", cmd], cd: dir, stderr_to_stdout: true, timeout: timeout) do
      {_, 0} -> :ok
      {out, :timeout} -> {:error, " (timed out)", out}
      {out, code} -> {:error, " (exit #{code})", out}
    end
  end

  defp tail(out), do: out |> String.trim() |> String.split("\n") |> Enum.take(-25) |> Enum.join("\n")

  @doc false
  def land(ctx, name, tests, check, node) do
    w = must(ctx, name)
    repo = repo_of(ctx, w)
    tests = String.trim(to_string(tests || ""))
    check = if check in [nil, ""], do: nil, else: to_string(check)
    if tests == "" and check == nil, do: fail("tests_required", "say what you ran: hub_worktree{op:\"land\", name:\"#{name}\", tests:\"<the suites that passed, e.g. ext 906 pass, e2e 124 pass>\"} (or check:\"<command>\" to have it run in the worktree first)")
    main = main_branch(repo) || fail("no_main", "no main branch in #{repo}: set git config polianka.main to its name")
    if git_on_branch?(repo, main), do: fail("release_on_branch", "the release checkout #{repo} is on branch #{main}. Detach it (git checkout --detach) so land can move the branch without changing its files.")
    dirty = dirty_files(w["path"])
    if dirty != [], do: fail("dirty", "#{name} has uncommitted work (#{Enum.join(Enum.take(dirty, 4), ", ")}#{if length(dirty) > 4, do: ", …", else: ""}). Next: hub_worktree{op:\"commit\", name:\"#{name}\", message:\"<one line>\"}, then land again.")

    # the rebase and the check run outside the land lock (land_loop takes it only to move the ref)
    {sha, before} = land_loop(ctx, w, repo, main, check, 0)
    s = shortstat(repo, [before, sha])
    commits = count(repo, "#{before}..#{sha}")
    rm = remove(ctx, name, false, node || w["owner"], "landed")
    safe(fn -> Polianka.Worktrees.main_moved(repo) end)
    %{sha: sha, main: main, files: s.files, lines: s.ins + s.del, commits: commits, checked: check != nil, removed: rm.removed}
  end

  # rebase and check run in the tree, outside the land lock. The lock is taken only to move the ref, and only if
  # main is still where the rebase started; if main moved, the rebase and the check run again (three tries at most)
  defp land_loop(ctx, w, repo, main, check, attempt) do
    seen = gitok!(repo, ["rev-parse", "refs/heads/" <> main])
    case Git.code(w["path"], ["rebase", main], timeout: @long) do
      {:ok, 0, _} -> :ok
      _ -> rebase_conflict(w, repo, main)
    end

    if check do
      case run_check(check, w["path"]) do
        :ok -> :ok
        {:error, why, out} -> fail("tests_failed", "check `#{check}` failed#{why} after rebasing on #{main}; nothing landed. Fix, commit, land again.\n#{tail(out)}")
      end
    end

    new = gitok!(w["path"], ["rev-parse", "HEAD"])
    # a ref move: no file or index changes in any checkout; it fails cleanly if main moved meanwhile
    moved =
      with_land_lock(ctx, fn ->
        (gitok!(repo, ["rev-parse", "refs/heads/" <> main]) == seen) and
          match?({:ok, 0, _}, Git.code(repo, ["update-ref", "refs/heads/" <> main, new, seen], timeout: @long))
      end)

    cond do
      moved -> {new, seen}
      attempt < 2 -> land_loop(ctx, w, repo, main, check, attempt + 1)
      true -> fail("ff_failed", "moving #{main} to #{w["branch"]} failed: #{main} kept moving while landing (3 tries). Nothing changed. Land again.")
    end
  end

  # hub_worktree adopt: a new tree at the release checkout's HEAD that carries its uncommitted tracked diff
  # and its untracked, not-ignored files. It reads the release checkout only; nothing is reset there.
  @doc false
  def adopt(ctx, a) do
    repo = resolve_repo(ctx, a[:cwd])
    head = gitok!(repo, ["rev-parse", "HEAD"])
    w = create(ctx, %{name: a.name, purpose: a[:purpose] || "fix", owner: a[:owner], cwd: repo, base: head})
    path = w["path"]
    diff = case Git.run(repo, ["diff", "HEAD", "--binary"], timeout: @long) do
      {:ok, o} -> o
      _ -> fail("git_failed", "reading the uncommitted diff of #{repo} failed")
    end
    tracked = String.trim(diff) != ""
    if tracked do
      patch = Path.join(dev(ctx), "adopt-#{a.name}.patch")
      File.mkdir_p!(Path.dirname(patch))
      File.write!(patch, diff)
      try do
        case Git.code(path, ["apply", "--binary", patch], timeout: @long) do
          {:ok, 0, _} -> :ok
          {_, _, out} -> fail("adopt_failed", "applying the diff of #{repo} to #{path} failed: #{first_lines(out, 6)}")
        end
      after
        File.rm(patch)
      end
    end
    # the source set the build guard checks: untracked files under these paths only (not dev/ or var/, not nested trees)
    untracked =
      case Git.run(repo, ["ls-files", "-o", "--exclude-standard", "-z", "--", "lib", "config", "rel", "mix.exs", "mix.lock", "native", "priv"], timeout: @long) do
        {:ok, o} -> String.split(o, "\0", trim: true)
        _ -> []
      end
    for f <- untracked do
      dst = Path.join(path, f)
      File.mkdir_p!(Path.dirname(dst))
      File.cp!(Path.join(repo, f), dst)
    end
    %{w: w, tracked: tracked, untracked: untracked}
  end

  defp conflict_list(dir) do
    case Git.run(dir, ["diff", "--name-only", "--diff-filter=U"]) do
      {:ok, o} -> String.split(o, "\n", trim: true)
      _ -> []
    end
  end

  defp conflict_files(dir) do
    case conflict_list(dir) do
      [] -> "some files"
      xs -> Enum.join(xs, ", ")
    end
  end

  # a rebase of a tree on main conflicted: name the files and the newest main commit since the fork that touches them
  # (the commit that landed first). The rebase is aborted; the tree's own work is untouched.
  defp rebase_conflict(w, repo, main) do
    files = conflict_list(w["path"])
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
    fail("conflict",
      "rebasing #{w["branch"]} on #{main} conflicts in #{names}. " <>
        if(landed, do: "The commit that landed first: #{landed}. ", else: "") <>
        "Nothing changed (the rebase was aborted). Next: hub_worktree{op:\"merge\", name:\"#{w["name"]}\", from:\"#{main}\"} brings that work into your tree; resolve the conflict there, commit, then land again.")
  end

  # the unlanded trees of a repo: polianka/wt/* branches that main does not contain
  defp unlanded_trees(repo) do
    case Git.run(repo, ["for-each-ref", "--format=%(refname:short)", "refs/heads/polianka/wt/"], timeout: 30_000) do
      {:ok, o} ->
        merged = merged_branches(repo)
        o |> String.split("\n", trim: true) |> Enum.reject(&MapSet.member?(merged, &1))
      _ -> []
    end
  end

  # the files a tree branch changes on top of main (committed changes only), cached per branch tip and main tip
  defp branch_files(repo, main, branch) do
    tip = ref_sha(repo, "refs/heads/" <> branch)
    mt = ref_sha(repo, "refs/heads/" <> main)
    key = {__MODULE__, :files, repo, branch}
    cached = :persistent_term.get(key, nil)
    cond do
      is_nil(tip) or is_nil(mt) -> []
      match?({^tip, ^mt, _}, cached) -> elem(cached, 2)
      true ->
        files =
          case Git.run(repo, ["diff", "--name-only", "#{mt}...#{tip}"], timeout: 30_000) do
            {:ok, o} -> String.split(o, "\n", trim: true)
            _ -> []
          end
        :persistent_term.put(key, {tip, mt, files})
        files
    end
  end

  defp ref_sha(repo, ref) do
    case Git.run(repo, ["rev-parse", "--verify", "-q", ref], timeout: 10_000) do
      {:ok, o} -> case String.trim(o) do "" -> nil; sha -> sha end
      _ -> nil
    end
  end

  # committed files this tree shares with the other unlanded trees of its repo (rule 4: warn early)
  defp overlaps(ctx, repo, branch) do
    case main_branch(repo) do
      nil -> []
      main ->
        own = branch_files(repo, main, branch)
        others = if own == [], do: [], else: unlanded_trees(repo) -- [branch]
        Enum.flat_map(others, fn other ->
          theirs = branch_files(repo, main, other)
          case Enum.filter(own, &(&1 in theirs)) do
            [] -> []
            shared -> [%{"tree" => tree_label(other, ctx[:topic]), "branch" => other, "files" => shared}]
          end
        end)
    end
  end

  defp overlap_text(ovs) do
    Enum.map_join(ovs, "", fn o -> " Also changed in unlanded tree #{o["tree"]}: #{Enum.join(o["files"], ", ")}." end)
  end

  defp tree_label(branch, topic) do
    own = "polianka/wt/#{topic}/"
    if String.starts_with?(branch, own),
      do: String.replace_prefix(branch, own, ""),
      else: String.replace_prefix(branch, "polianka/wt/", "")
  end

  # a tree based on another unlanded tree carries that tree's changes, so it lands after that tree
  defp based_on_tree(ctx, repo, base) do
    br = base |> to_string() |> String.replace_prefix("refs/heads/", "")
    main = main_branch(repo)
    if main && String.starts_with?(br, "polianka/wt/") && (br in unlanded_trees(repo)),
      do: %{"tree" => tree_label(br, ctx[:topic]), "branch" => br, "files" => branch_files(repo, main, br)}
  end

  defp based_text(nil), do: ""
  defp based_text(b) do
    " Based on unlanded tree #{b["tree"]}, which changes #{Enum.join(b["files"], ", ")}: land that tree first; this one lands after it."
  end

  defp branch_hint(repo) do
    case Git.run(repo, ["for-each-ref", "--sort=-committerdate", "--format=%(refname:short)", "refs/heads"]) do
      {:ok, o} ->
        case String.split(o, "\n", trim: true) do
          [] -> "no local branches"
          xs -> "branches: " <> Enum.join(Enum.take(xs, 8), ", ") <> if(length(xs) > 8, do: ", …", else: "")
        end
      _ -> "no local branches"
    end
  end

  defp resolve_side(ctx, repo, ref, side) do
    r = String.trim(to_string(ref || ""))
    if r == "", do: fail("bad_args", "#{side}: a branch, a worktree name#{if side == :from, do: ", a tag or a sha", else: ""}")
    if Regex.match?(~r/[\s\x00]/, r) or String.starts_with?(r, "-"), do: fail("bad_args", "#{side}: #{inspect(r)} is not a ref")
    w = get(ctx, r)
    branch = if w && repo_of(ctx, w) == repo, do: w["branch"], else: String.replace_prefix(r, "refs/heads/", "")
    case Git.code(repo, ["rev-parse", "--verify", "-q", "refs/heads/#{branch}^{commit}"]) do
      {:ok, 0, o} -> %{label: branch, branch: branch, commit: String.trim(o)}
      _ ->
        if side == :into, do: fail("unknown_ref", "into: no local branch or worktree named #{r} in #{Path.basename(repo)} (#{branch_hint(repo)}). The target must be a branch; to start one: hub_worktree{op:\"create\", name, base}.")
        case Git.code(repo, ["rev-parse", "--verify", "-q", "#{r}^{commit}"]) do
          {:ok, 0, o} -> %{label: r, branch: nil, commit: String.trim(o)}
          _ -> fail("unknown_ref", "from: #{r} is not a branch, worktree, tag or commit in #{Path.basename(repo)} (#{branch_hint(repo)}).")
        end
    end
  end

  defp with_temp_tree(repo, sha, link?, fun) do
    dir = Path.join(realpath(System.tmp_dir!()), "pk-merge-#{System.unique_integer([:positive])}-#{:erlang.phash2(make_ref())}")
    case Git.run(repo, ["worktree", "add", "-q", "--detach", dir, sha], timeout: @long) do
      {:ok, _} -> :ok
      {:error, e} -> fail("git_failed", "could not create a temporary worktree: #{detail(e)}")
    end
    try do
      if link?, do: link_deps(repo, dir)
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
    do: %Fail{code: "conflict", message: "#{what} #{label} into #{into} conflicts in #{conflict_files(dir)}. Nothing changed (the merge ran in a temporary worktree and was aborted; no ref moved). Next: resolve it on a branch of your own: hub_worktree{op:\"merge\", from:\"#{into}\", into:\"<your worktree>\"} fixes the conflicts there, commit, then merge again."}

  @doc false
  def merge(ctx, a) do
    strategy = a[:strategy] || "merge"
    strategy = if strategy == "", do: "merge", else: to_string(strategy)
    unless strategy in @strategies, do: fail("bad_args", "strategy: one of #{Enum.join(@strategies, ", ")} (default merge: a fast-forward when the target is simply behind, else a merge commit)")
    named = get(ctx, to_string(a.into)) || get(ctx, to_string(a.from))
    repo =
      cond do
        a[:repo] -> resolve_repo(ctx, Path.expand(to_string(a.repo), ctx[:cwd] || root(ctx)))
        named -> repo_of(ctx, named)
        true -> default_repo(ctx)
      end
    from = resolve_side(ctx, repo, a.from, :from)
    into = resolve_side(ctx, repo, a.into, :into)
    if from.branch && from.branch == into.branch, do: fail("bad_args", "from and into are the same branch (#{into.label})")
    tests = String.trim(to_string(a[:tests] || ""))
    check = if a[:check] in [nil, ""], do: nil, else: to_string(a.check)
    main = main_branch(repo)
    if into.branch == main and tests == "" and check == nil, do: fail("tests_required", "#{into.label} is the checkout's main branch: say what you ran: {tests:\"<the suites that passed, e.g. ext 906 pass, e2e 124 pass>\"} (or check:\"<command>\" to have it run on the merged result first)")
    msg0 = if strategy == "squash", do: "Squash #{from.label} into #{into.label}", else: "Merge #{from.label} into #{into.label}"
    message = case String.trim(to_string(a[:message] || "")) do "" -> msg0; m -> m end
    st = %{repo: repo, from: from, into: into, strategy: strategy, message: message, check: check, main: main, tests: tests, node: a[:node]}
    with_land_lock(ctx, fn -> merge_loop(ctx, st, 0) end)
  end

  defp default_repo(ctx) do
    resolve_repo(ctx, nil)
  rescue
    _ in Fail ->
      known = known_repos(ctx)
      case known do
        [one] -> one
        _ -> fail("bad_repo", "which repo? #{if known != [], do: "known: #{Enum.map_join(known, ", ", &Path.basename/1)}; ", else: ""}pass repo:<a dir inside it>")
      end
  end

  # ------------------------------------------------------------------ sweep (spec rule 5)

  # The manager's one list of what can be deleted, per repo. Offered for one delete card: a tree that is merged into
  # its repo's main branch, clean, and owned by a session that is no longer running; a merged branch with no tree.
  # Shown and never offered: trees with unmerged or uncommitted work, trees of running sessions, broken trees, and
  # strays. Nothing is deleted here: the approved run of scripts/sweep-delete.sh deletes from the plan this writes
  # and re-checks each item first.
  @doc false
  def sweep(ctx) do
    if ctx[:role] != "manager",
      do: fail("manager_only", "hub_worktree sweep is the manager's: it lists every repo's trees for one delete card")

    rows = known_repos(ctx) |> Enum.flat_map(&sweep_scan/1)
    offered = Enum.filter(rows, &(&1.verdict == :offer))
    script = sweep_script(ctx)
    cwd = Path.dirname(Path.dirname(script))
    dir = Path.join(dev(ctx), "sweep")
    File.mkdir_p!(dir)
    plan = Path.join(dir, "plan-#{System.system_time(:second)}.tsv")
    File.write!(plan, Enum.map_join(offered, &plan_line/1))
    repos = rows |> Enum.map(& &1.repo) |> Enum.uniq()
    argv = ["sh", script, plan]
    trees = for r <- offered, r.kind == :tree, do: r.path
    paths = [dir | trees] ++ Enum.map(repos, &Path.join(&1, ".git"))
    n_trees = Enum.count(offered, &(&1.kind == :tree))
    n_branches = Enum.count(offered, &(&1.kind == :branch))
    kb = offered |> Enum.map(&(&1.kb || 0)) |> Enum.sum()

    text =
      [
        "Sweep of #{length(repos)} repo#{pl(length(repos))}. Offered for one delete card: #{n_trees} tree#{pl(n_trees)} and #{n_branches} branch#{pl(n_branches)}, #{kb} KB.",
        Enum.map(offered, &sweep_line("offer", &1)),
        Enum.map(rows -- offered, &sweep_line(to_string(&1.verdict), &1)),
        "Plan: #{plan}. Delete card: hub_run_approved argv #{Enum.join(argv, " ")}, class data_delete, cwd #{cwd}, paths #{Enum.join(paths, " ")}."
      ]
      |> List.flatten()
      |> Enum.join("\n")

    %{text: text, plan: plan, argv: argv, cwd: cwd, paths: paths, offered: length(offered)}
  end

  defp sweep_scan(repo) do
    case main_branch(repo) do
      nil ->
        []

      main ->
        owners = owner_files(repo)
        merged = merged_branches(repo)
        trees = Enum.filter(trees_of(repo), &String.starts_with?(&1.branch || "", "polianka/wt/"))
        have = MapSet.new(trees, & &1.branch)

        tree_rows =
          Enum.map(trees, &sweep_tree(repo, main, &1, Map.get(owners, real(&1.path)) || %{}, merged))

        branch_rows =
          for b <- Enum.sort(MapSet.to_list(merged)), not MapSet.member?(have, b), do: sweep_branch(repo, main, b)

        tree_rows ++ branch_rows ++ sweep_strays(repo, trees)
    end
  end

  defp sweep_tree(repo, main, t, owner, merged) do
    sid = owner["session"]
    head = git_out(t.path, ["rev-parse", "HEAD"])
    dirty = git_out(t.path, ["status", "--porcelain"]) != ""

    verdict =
      cond do
        session_alive?(sid) -> :running
        head == nil -> :broken
        not MapSet.member?(merged, t.branch) -> :unmerged
        dirty -> :uncommitted
        true -> :offer
      end

    %{verdict: verdict, kind: :tree, repo: repo, main: main, path: t.path, branch: t.branch, sha: head, owner: sid,
      name: String.replace_prefix(t.branch, "polianka/wt/", ""), kb: du_kb(t.path)}
  end

  defp sweep_branch(repo, main, b) do
    %{verdict: :offer, kind: :branch, repo: repo, main: main, path: "-", branch: b,
      sha: git_out(repo, ["rev-parse", "refs/heads/#{b}"]), owner: nil, name: b, kb: 0}
  end

  defp sweep_strays(repo, trees) do
    known = MapSet.new(trees, &real(&1.path))

    case File.ls(wt_dir(repo)) do
      {:ok, names} ->
        names
        |> Enum.map(&real(Path.join(wt_dir(repo), &1)))
        |> Enum.filter(&(File.dir?(&1) and not MapSet.member?(known, &1)))
        |> Enum.map(&%{verdict: :stray, kind: :stray, repo: repo, main: nil, path: &1, branch: nil, sha: nil, owner: nil,
          name: Path.basename(&1), kb: du_kb(&1)})

      _ ->
        []
    end
  end

  # a session is running while its process is registered on this edge (the key runtime.ex uses for a live session)
  defp session_alive?(nil), do: false
  defp session_alive?(sid), do: Registry.lookup(Polianka.Registry, {:session, sid}) != []

  # the delete script is the polianka-elixir checkout's: the known repo with that name
  defp sweep_script(ctx) do
    case Enum.find(known_repos(ctx), &(Path.basename(&1) == "polianka-elixir")) do
      nil -> fail("no_checkout", "no polianka-elixir checkout is known here, so the sweep cannot name its delete script")
      repo -> Path.join(repo, "scripts/sweep-delete.sh")
    end
  end

  defp plan_line(r),
    do: Enum.join([to_string(r.kind), r.repo, r.main, r.path, r.branch, r.sha || "-", r.owner || "-"], "\t") <> "\n"

  defp sweep_line(tag, r),
    do: "  #{tag} #{r.kind} #{r.name} (#{Path.basename(r.repo)}) #{r.kb || 0} KB#{if r.owner, do: ", owner #{r.owner}", else: ""}"

  defp git_out(dir, args) do
    case Git.run(dir, args, timeout: 60_000) do
      {:ok, o} -> String.trim(o)
      _ -> nil
    end
  rescue
    _e in [ErlangError, ArgumentError, File.Error] -> nil
  end

  defp du_kb(path) do
    case System.cmd("du", ["-sk", path], stderr_to_stdout: true) do
      {out, 0} -> out |> String.split() |> hd() |> String.to_integer()
      _ -> nil
    end
  rescue
    _e in [ErlangError, ArgumentError] -> nil
  end

  defp known_repos(ctx) do
    running = Registry.select(Polianka.Worktrees.Registry, [{{:"$1", :_, :_}, [], [:"$1"]}])
    r = root(ctx)

    kids =
      case File.ls(r) do
        {:ok, xs} -> for d <- xs, not String.starts_with?(d, "."), d not in ["dev", "node_modules"], File.exists?(Path.join([r, d, ".git"])), do: Path.join(r, d)
        _ -> []
      end

    (running ++ [main_checkout(r)] ++ Enum.map(kids, &main_checkout/1)) |> Enum.reject(&is_nil/1) |> Enum.uniq()
  end

  defp noop(st, before), do: %{sha: before, before: before, into: st.into.label, from: st.from.label, strategy: st.strategy, noop: true, commits: 0, files: 0, lines: 0, checked: false, checked_out_at: nil, main: st.into.branch == st.main}

  defp merge_loop(_ctx, _st, attempt) when attempt >= 3, do: fail("ref_moved", "the target kept moving; nothing changed. Retry.")

  defp merge_loop(ctx, st, attempt) do
    %{repo: repo, from: from, into: into, strategy: strategy} = st
    before = gitok!(repo, ["rev-parse", "refs/heads/#{into.branch}"])
    from_sha = if from.branch, do: gitok!(repo, ["rev-parse", "refs/heads/#{from.branch}"]), else: from.commit

    if ancestor?(repo, from_sha, before) do
      noop(st, before)
    else
      can_ff = ancestor?(repo, before, from_sha)
      if strategy == "ff" and not can_ff do
        n = count(repo, "#{from_sha}..#{before}")
        fail("not_ff", "#{into.label} is not an ancestor of #{from.label} (#{into.label} has #{n} commit#{pl(n)} that #{from.label} lacks), so it cannot fast-forward. Nothing changed. Next: strategy:\"merge\" (merge commit), \"rebase\" (replay #{from.label} on #{into.label}, then fast-forward) or \"squash\".")
      end

      build = fn dir ->
        case strategy do
          "merge" when can_ff -> from_sha
          "merge" ->
            case Git.code(dir, ["merge", "--no-ff", "--no-edit", "-m", st.message, from_sha], timeout: @long) do
              {:ok, 0, _} -> gitok!(dir, ["rev-parse", "HEAD"])
              _ -> raise conflict_of(dir, from.label, into.label, "merging")
            end
          "squash" ->
            case Git.code(dir, ["merge", "--squash", from_sha], timeout: @long) do
              {:ok, 0, _} -> :ok
              _ -> raise conflict_of(dir, from.label, into.label, "squashing")
            end
            case Git.code(dir, ["diff", "--cached", "--quiet"]) do
              {:ok, 0, _} -> before
              _ ->
                case Git.run(dir, ["commit", "-q", "--no-verify", "-m", st.message], timeout: 120_000) do
                  {:ok, _} -> gitok!(dir, ["rev-parse", "HEAD"])
                  {:error, e} -> fail("commit_failed", "squash commit failed: #{detail(e)}")
                end
            end
          "rebase" ->
            case Git.code(dir, ["rebase", before], timeout: @long) do
              {:ok, 0, _} -> gitok!(dir, ["rev-parse", "HEAD"])
              _ ->
                e = conflict_of(dir, from.label, into.label, "rebasing")
                Git.code(dir, ["rebase", "--abort"])
                raise e
            end
          "ff" -> from_sha
        end
      end

      needs_tree = strategy in ["squash", "rebase"] or (strategy == "merge" and not can_ff) or st.check != nil
      tip =
        if needs_tree do
          start_at = if strategy == "rebase" or strategy == "ff" or (strategy == "merge" and can_ff), do: from_sha, else: before
          with_temp_tree(repo, start_at, st.check != nil, fn dir ->
            t = build.(dir)
            if st.check do
              case run_check(st.check, dir) do
                :ok -> :ok
                {:error, why, out} -> fail("tests_failed", "check `#{st.check}` failed#{why} on the merge of #{from.label} into #{into.label}; #{into.label} was not changed. Fix, then merge again.\n#{tail(out)}")
              end
            end
            t
          end)
        else
          from_sha
        end

      cond do
        tip == before -> noop(st, before)
        not ancestor?(repo, before, tip) ->
          fail("rewrites_history", "refusing: merging #{from.label} would rewrite #{into.label} (its tip #{short(before)} is not an ancestor of the result). Nothing changed.")
        true ->
          where = Enum.find_value(git_worktrees(repo), fn g -> if g.branch == into.branch and not g.prunable, do: g.path end)
          moved =
            if where do
              case Git.code(where, ["merge", "--ff-only", tip], timeout: @long) do
                {:ok, 0, _} -> :ok
                {_, _, out} ->
                  if String.trim(gitok!(repo, ["rev-parse", "refs/heads/#{into.branch}"])) != before and attempt < 2, do: :retry,
                    else: fail("ff_failed", "fast-forwarding #{into.label} to #{short(tip)} in #{where} failed: #{first_lines(out, 6)}. That working tree may have uncommitted edits on the same files; wait for them to commit, then merge again.")
                _ -> fail("ff_failed", "fast-forwarding #{into.label} timed out")
              end
            else
              case Git.code(repo, ["update-ref", "-m", "polianka merge #{from.label}", "refs/heads/#{into.branch}", tip, before]) do
                {:ok, 0, _} -> :ok
                _ -> if attempt < 2, do: :retry, else: fail("ref_moved", "#{into.label} moved while merging; nothing changed. Retry.")
              end
            end

          if moved == :retry do
            merge_loop(ctx, st, attempt + 1)
          else
            s = shortstat(repo, [before, tip])
            res = %{sha: tip, before: before, into: into.label, from: from.label, strategy: strategy, noop: false,
              commits: count(repo, "#{before}..#{tip}"), files: s.files, lines: s.ins + s.del, checked: st.check != nil,
              checked_out_at: where, main: into.branch == st.main}
            log_merge(ctx, res, st.node, st.tests)
            if into.branch == st.main, do: safe(fn -> Polianka.Worktrees.main_moved(repo) end)
            res
          end
      end
    end
  end

  defp log_merge(ctx, r, node, tests) do
    safe(fn ->
      f = Path.join(topic_dir(ctx), "merges.jsonl")
      File.mkdir_p!(Path.dirname(f))
      line = %{"at" => DateTime.utc_now() |> DateTime.to_iso8601(), "node" => node, "from" => r.from, "into" => r.into, "strategy" => r.strategy,
        "before" => r.before, "sha" => r.sha, "commits" => r.commits, "files" => r.files, "lines" => r.lines, "tests" => if(tests == "", do: nil, else: tests)}
      File.write!(f, JSON.encode!(line) <> "\n", [:append])
    end)
    if w = Enum.find(load(ctx), &(&1["branch"] == r.into)),
      do: emit(ctx, node || w["owner"], payload(w, "committed", %{"sha" => r.sha, "merged_from" => r.from}), "worktree #{w["name"]} merged #{r.from} (#{String.slice(r.sha, 0, 8)})")
  end

  # ------------------------------------------------------------------ remove

  @doc false
  def remove(ctx, name, force, node, _reason) do
    w = must(ctx, name)
    exists = File.exists?(w["path"])
    dirty = if exists, do: dirty_files(w["path"]), else: []
    repo = repo_of(ctx, w)

    if dirty != [] and not force do
      %{removed: false, dirty: true, files: dirty}
    else
      if exists do
        trash = Path.join(Path.dirname(w["path"]), ".trash")
        dest = Path.join(trash, "#{w["name"]}-#{System.unique_integer([:positive])}")
        File.mkdir_p(trash)
        case File.rename(w["path"], dest) do
          :ok ->
            Git.run(repo, ["worktree", "prune"])
            discard(dest)
          _ ->
            case Git.run(repo, ["worktree", "remove"] ++ (if dirty != [], do: ["--force"], else: []) ++ [w["path"]], timeout: @long) do
              {:ok, _} -> :ok
              _ -> File.rm_rf(w["path"]); Git.run(repo, ["worktree", "prune"])
            end
        end
      else
        Git.run(repo, ["worktree", "prune"])
      end
      safe(fn -> Polianka.Worktrees.Dirty.forget(w["path"]) end)
      deleted = branch_safe_to_delete?(repo, w) and match?({:ok, 0, _}, Git.code(repo, ["branch", "-D", w["branch"]]))
      Polianka.Worktrees.refresh_trees(repo)
      emit(ctx, node || w["owner"], payload(w, "removed", %{"dirty" => dirty != [], "branch_deleted" => deleted}),
        "worktree #{name} removed#{if dirty != [], do: " (uncommitted work discarded)", else: ""}")
      %{removed: true, branch_deleted: deleted, dirty: dirty != []}
    end
  end

  defp branch_safe_to_delete?(repo, w) do
    case Git.code(repo, ["rev-parse", "--verify", "-q", "refs/heads/#{w["branch"]}"]) do
      {:ok, 0, o} -> (h = String.trim(o)) == w["base_commit"] or ancestor?(repo, h, "HEAD")
      _ -> false
    end
  end

  defp discard(dir) do
    Polianka.Bg.start("worktree discard #{dir}", fn ->
      case System.cmd("rm", ["-rf", "--", dir], stderr_to_stdout: true) do
        {_, 0} -> :ok
        {out, st} -> Logger.warning("worktree discard #{dir}: rm exited #{st}: #{String.trim(out)}")
      end
    end)
  end

  # ------------------------------------------------------------------ hub_git read / apply

  @doc false
  def git_read(ctx, args) do
    if args == [], do: fail("bad_args", "op read needs args, e.g. {op:\"read\", args:[\"log\",\"--oneline\",\"-5\"]}")
    if Enum.any?(args, &String.contains?(&1, ["\n", <<0>>])), do: fail("bad_args", "no newlines in git arguments")
    if why = git_not_ro(args), do: fail("not_read_only", "git #{hd(args)} is not read-only here (#{why}). To change things: hub_git apply/commit on a worktree, then land.")
    base = main_checkout(ctx[:cwd] || root(ctx)) || root(ctx)
    {dir, args} =
      case args do
        ["-C", d | rest] -> {git_dir_allowed!(ctx, base, d), rest}
        _ -> {base, args}
      end
    args =
      case args do
        [sub | rest] when sub in ~w(diff show log whatchanged) -> [sub, "--no-ext-diff", "--no-textconv" | rest]
        _ -> args
      end
    args = @git_safe_cfg ++ args
    {out, _} =
      try do
        case Git.code(dir, args, timeout: 30_000, env: @git_safe_env, lock: false) do
          {:ok, c, o} -> {o, c}
          {:error, e} -> {"git: #{inspect(e)}", 1}
        end
      rescue
        e -> {Exception.message(e), 1}
      end
    out = String.trim(out)
    cond do
      out == "" -> "(no output)"
      String.length(out) > @max_out -> String.slice(out, 0, @max_out) <> "\n… (#{String.length(out)} chars; narrow the query)"
      true -> out
    end
  end

  # `-C dir` must resolve (symlinks included) to the topic checkout or one of its worktrees.
  defp git_dir_allowed!(ctx, base, d) do
    r = Polianka.GitLock.realpath(Path.expand(d, base))
    roots = [base | Enum.map(load(ctx), & &1["path"])] |> Enum.reject(&is_nil/1) |> Enum.map(&Polianka.GitLock.realpath/1)
    if Enum.any?(roots, &(r == &1 or String.starts_with?(r, &1 <> "/"))) and File.dir?(r),
      do: r,
      else: fail("not_read_only", "git -C #{d} is outside this topic's checkout and worktrees")
  end

  @doc "Why `git args` is not read-only, or nil. Only a leading `-C <dir>` global option is allowed."
  def git_not_ro(args) do
    rest0 = case args do ["-C", _ | r] -> r; r -> r end
    {sub, rest} = case rest0 do [] -> {"status", []}; [s | r] -> {s, r} end
    br = ~r/^(-a|-r|-v|-vv|--all|--remotes|--list|-l|--show-current|--contains|--merged|--no-merged|--points-at|--sort=.*|--format=.*)$/
    cond do
      String.starts_with?(sub, "-") -> "global git option #{sub} is not allowed (only a leading -C <worktree>)"
      bad = Enum.find(rest, &Regex.match?(@git_bad_opt, &1)) -> "option #{bad} can run commands, write files or leave the repo"
      sub in @git_ro -> nil
      sub == "branch" and Enum.all?(rest, fn x -> Regex.match?(br, x) or (not String.starts_with?(x, "-") and ("--list" in rest or Enum.any?(rest, &Regex.match?(~r/^--(contains|merged|no-merged|points-at)$/, &1)))) end) -> nil
      sub == "tag" and Enum.all?(rest, fn x -> Regex.match?(~r/^(-l|--list|-n\d*|--contains|--sort=.*)$/, x) or "-l" in rest or "--list" in rest end) -> nil
      sub == "remote" and Enum.all?(rest, fn x -> x in ["-v", "get-url"] or (not String.starts_with?(x, "-") and List.first(rest) == "get-url") end) -> nil
      sub == "stash" and List.first(rest) in ["list", "show"] -> nil
      sub == "worktree" and List.first(rest) == "list" -> nil
      sub == "config" and Enum.any?(rest, &(&1 in ["--get", "--get-all", "--list", "-l", "--get-regexp"])) and
          not Enum.any?(rest, &(&1 in ["--file", "-f", "--blob", "--global", "--system", "--add", "--unset", "--unset-all", "--replace-all", "--edit", "-e", "--rename-section", "--remove-section"] or String.starts_with?(&1, "--file="))) -> nil
      true -> "git #{sub} changes the repository or is not allowlisted"
    end
  end

  defp git_apply(ctx, name, patch) do
    w = git_must(ctx, name)
    if String.trim(patch) == "", do: fail("bad_args", "patch: the unified diff text")
    if byte_size(patch) > 2_000_000, do: fail("bad_args", "patch is over 2 MB; split it")
    for [_, f] <- Regex.scan(~r/^(?:---|\+\+\+) (?:a\/|b\/)?(\S+)/m, patch), f != "/dev/null" do
      if String.starts_with?(f, "/") or ".." in String.split(f, "/") or Regex.match?(~r/^\.git(\/|$)/, f),
        do: fail("bad_args", "patch path #{f} is outside the worktree (no absolute paths, .., .git)")
    end
    pf = Path.join(System.tmp_dir!(), "pk-patch-#{System.unique_integer([:positive])}")
    File.write!(pf, patch)
    try do
      case Git.run(w["path"], ["apply", "--check", "--whitespace=nowarn", pf]) do
        {:ok, _} -> :ok
        {:error, e} -> fail("apply_failed", "the patch does not apply to #{w["name"]}: #{detail(e)}. Regenerate it against the worktree's files (hub_git read {args:[\"-C\",\"#{w["path"]}\",\"diff\"]}).")
      end
      case Git.run(w["path"], ["apply", "--whitespace=nowarn", pf]) do
        {:ok, _} -> :ok
        {:error, e} -> fail("apply_failed", detail(e))
      end
    after
      File.rm(pf)
    end
    st = case Git.run(w["path"], ["diff", "--shortstat"]) do {:ok, o} -> String.trim(o); _ -> "" end
    "Applied to #{w["name"]} (not committed): #{if st == "", do: "no change", else: st}. Next: hub_git{op:\"commit\", worktree:\"#{w["name"]}\", message:\"<one line>\"}, then {op:\"land\", worktree:\"#{w["name"]}\", tests:\"…\"}."
  end

  # ------------------------------------------------------------------ helpers

  defp gitok!(dir, args, code \\ "git_failed") do
    case Git.run(dir, args, timeout: @long) do
      {:ok, o} -> String.trim(o)
      {:error, e} -> fail(code, detail(e))
    end
  end

  defp ancestor?(repo, a, b), do: match?({:ok, 0, _}, Git.code(repo, ["merge-base", "--is-ancestor", a, b]))

  defp count(repo, range) do
    case Git.run(repo, ["rev-list", "--count", range]) do
      {:ok, o} -> case Integer.parse(String.trim(o)) do {n, _} -> n; _ -> 0 end
      _ -> 0
    end
  end

  defp shortstat(dir, refs) do
    case Git.run(dir, ["diff", "--shortstat" | refs], timeout: @long) do
      {:ok, o} -> parse_shortstat(o)
      _ -> %{files: 0, ins: 0, del: 0}
    end
  end

  @doc false
  def parse_shortstat(s) do
    n = fn re -> case Regex.run(re, s) do [_, d] -> String.to_integer(d); _ -> 0 end end
    %{files: n.(~r/(\d+) files? changed/), ins: n.(~r/(\d+) insertions?\(\+\)/), del: n.(~r/(\d+) deletions?\(-\)/)}
  end

  @doc false
  def slug?(s, max), do: is_binary(s) and s != "" and String.length(s) <= max and Regex.match?(~r/^[a-z0-9][a-z0-9._-]*$/, s) and not String.contains?(s, "..")

  @doc false
  def detail({:exit, c, out}) do
    case first_lines(out, 4) do
      "" -> "git exited with status #{c} and printed nothing"
      text -> text
    end
  end
  def detail(:timeout), do: "timed out"
  def detail(:lock_timeout),
    do: "another git operation still holds this checkout's lock (waited 60 s); retry in a moment"
  def detail(other), do: "git failed: #{inspect(other, limit: 10)}"

  defp first_lines(out, n), do: to_string(out) |> String.trim() |> String.split("\n") |> Enum.take(n) |> Enum.join(" | ")

  defp short(nil), do: ""
  defp short(sha), do: String.slice(sha, 0, 10)
  defp pl(1), do: ""
  defp pl(_), do: "s"
  defp s(nil), do: ""
  defp s(v), do: to_string(v)

  defp smap(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp safe(f) do
    f.()
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end
end
