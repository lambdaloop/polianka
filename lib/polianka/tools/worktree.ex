defmodule Polianka.Tools.Worktree do
  @moduledoc """
  `hub_worktree` and `hub_git` on the edge: a port of TS `ext/src/build/worktree.ts`
  (WorktreeManager), `ext/src/build/hubgit.ts` (HubGit) and the tool cases in
  `ext/src/runtime/root.ts:4680-4695,4838-4906`.

  Layout (as in TS): the root folder `root` holds `dev/`; worktrees live in
  `<repo>/dev/worktrees/<name>` (in the repo it belongs to) on branch `polianka/wt/<topic>/<name>`; the trees are read from git
  (no registry file), merges are logged to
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

  alias Polianka.Tools.Worktree.Changes
  alias Polianka.Tools.Worktree.GitTool
  alias Polianka.Tools.Worktree.Land
  alias Polianka.Tools.Worktree.LandJobs
  alias Polianka.Tools.Worktree.Lifecycle
  alias Polianka.Tools.Worktree.MergeLoop
  alias Polianka.Tools.Worktree.Sweep
  alias Polianka.Tools.Worktree.Trees
  alias Polianka.Tools.Worktree.Util
  alias Polianka.Worktrees.LandCheck

  defmodule Fail do
    @moduledoc "The error raised inside the worktree modules and turned into `{:error, \"code: message\"}` by `run/2`."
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
    {call_id, args} = Map.pop(args || %{}, "_call_id")
    ctx = if call_id, do: Map.put(ctx, :call_id, call_id), else: ctx
    {text, details} = if args["git"], do: hub_git(ctx, Map.delete(args, "git")), else: hub_worktree(ctx, args)

    # a land or merge always says what happened: an empty result would leave the caller unable to tell landed from not
    if args["op"] in ["land", "merge"] and String.trim(to_string(text)) == "",
      do: Util.fail("internal", "#{args["op"]} returned no result text")

    {:ok, %{"text" => text, "details" => details}}
  rescue
    e in Fail -> {:error, "#{e.code}: #{e.message}"}
    e -> {:error, "internal: #{Exception.message(e)}"}
  catch
    k, e -> {:error, "internal: #{k} #{inspect(e, limit: 8)}"}
  end

  # ------------------------------------------------------------------ tool cases (root.ts)

  @doc false
  def manager?(ctx),
    do: ctx[:role] in ["manager", "root"] or (ctx[:root_sid] != nil and ctx[:root_sid] == ctx.session_id)

  defp hub_git(ctx, args) do
    unless manager?(ctx), do: Util.fail("refused", "hub_git is the manager's tool; sessions use hub_worktree")
    git_op(ctx, to_string(args["op"] || "read"), args)
  end

  defp git_op(ctx, "read", args), do: git_op_read(ctx, args)
  defp git_op(ctx, "apply", args), do: git_op_apply(ctx, args)
  defp git_op(ctx, "commit", args), do: git_op_commit(ctx, args)
  defp git_op(ctx, "land", args), do: git_op_land(ctx, args)
  defp git_op(ctx, "merge", args), do: git_op_merge(ctx, args)
  defp git_op(_ctx, _op, _args), do: Util.fail("invalid_args", "op: read|apply|commit|land|merge")

  defp git_op_read(ctx, args) do
    {GitTool.git_read(ctx, List.wrap(args["args"]) |> Enum.map(&to_string/1)), %{}}
  end

  defp git_op_apply(ctx, args) do
    {GitTool.git_apply(ctx, Util.s(args["worktree"]), Util.s(args["patch"])), %{}}
  end

  defp git_op_commit(ctx, args) do
    w = Trees.git_must(ctx, Util.s(args["worktree"]))
    r = Changes.commit(ctx, w["name"], args["message"], nil)

    {if(r.sha,
       do:
         "Committed #{Util.short(r.sha)} on #{w["name"]} (#{r.diff_files} files, #{r.diff_lines} lines vs base). Next: hub_git{op:\"land\", worktree:\"#{w["name"]}\", tests:\"…\"}.",
       else: "Nothing to commit in #{w["name"]}."
     ), %{}}
  end

  defp git_op_land(ctx, args) do
    w = Trees.git_must(ctx, Util.s(args["worktree"]))

    land_or_queued(ctx, w["name"], args, nil, nil, fn r ->
      {"Landed #{w["name"]} on #{r.main}: #{Util.short(r.sha)} (#{r.commits} commit#{Util.pl(r.commits)}, #{r.files} files, #{r.lines} lines). The worktree is removed. Deploy it: hub_action deploy #{Util.short(r.sha)}.",
       Map.reject(%{"sha" => r.sha, "main" => r.main, "request" => r[:request]}, fn {_k, v} -> is_nil(v) end)}
    end)
  end

  defp git_op_merge(ctx, args) do
    merge_recorded(ctx, Util.s(args["into"]), Util.s(args["from"]), fn ->
      r =
        MergeLoop.merge(ctx, %{
          from: Util.s(args["from"]),
          into: Util.s(args["into"]),
          strategy: args["strategy"],
          message: args["message"],
          tests: args["tests"],
          check: args["check"],
          repo: args["repo"],
          node: nil
        })

      if r.noop do
        {"#{r.into} already contains #{r.from}: nothing to merge (#{Util.short(r.sha)}).",
         %{"sha" => r.sha, "noop" => true}}
      else
        {merged_text(r), %{"sha" => r.sha, "noop" => false}}
      end
    end)
  end

  # A merge is recorded like a land (LandJobs, kind "merge"): a late result reaches the session by wake, or by its next
  # hub_worktree call when the wake fails, and a restart ends a merge that was running as interrupted.
  defp merge_recorded(ctx, into, from, fun) do
    job =
      LandJobs.queue(ctx.topic, %{
        "kind" => "merge",
        "name" => into,
        "main" => into,
        "branch" => from,
        "session" => ctx.session_id
      })

    {text, details} =
      try do
        fun.()
      rescue
        e in Fail ->
          LandJobs.finish(job, "failed", %{"code" => to_string(e.code), "text" => e.message})
          reraise e, __STACKTRACE__

        e ->
          LandJobs.finish(job, "failed", %{"code" => "error", "text" => "the merge crashed: #{Exception.message(e)}"})
          reraise e, __STACKTRACE__
      catch
        :exit, reason ->
          LandJobs.finish(job, "failed", %{"code" => "error", "text" => "the merge stopped: #{inspect(reason)}"})
          exit(reason)
      end

    LandJobs.finish(job, "landed", %{"text" => text})
    {text, details}
  end

  defp merged_text(r) do
    where =
      if r.checked_out_at,
        do: " (checked out at #{r.checked_out_at}; fast-forwarded there, its edits kept)",
        else: ""

    next = if r.main, do: " It is on #{r.into}: deploy it with hub_action deploy #{Util.short(r.sha)}.", else: ""

    "Merged #{r.from} into #{r.into} (#{r.strategy}): #{Util.short(r.before)} → #{Util.short(r.sha)}, #{r.commits} commit#{Util.pl(r.commits)}, #{r.files} files, #{r.lines} lines#{if r.checked, do: "; your check passed on the result", else: ""}#{if r.gated, do: "; the land check (lint and the affected tests) passed on the result", else: ""}#{where}.#{next}"
  end

  defp hub_worktree(ctx, args) do
    # a land whose result did not reach this session (its wake failed, or it ended on a restart) is shown first
    pend = pending_for(ctx)

    case hub_op(to_string(args["op"] || "list"), ctx, args, ctx.session_id) do
      {text, details} when pend != [] ->
        Enum.each(pend, &LandJobs.delivered({ctx.topic, &1["id"]}))
        {LandJobs.pending_text(pend) <> text, details}

      other ->
        other
    end
  end

  defp pending_for(ctx) do
    if is_binary(ctx[:topic]), do: LandJobs.pending(ctx.topic, ctx.session_id), else: []
  end

  defp hub_op("create", ctx, args, sid), do: wt_create(ctx, args, sid)
  defp hub_op("commit", ctx, args, sid), do: wt_commit(ctx, args, sid)
  defp hub_op("diff", ctx, args, sid), do: wt_diff(ctx, args, sid)
  defp hub_op("list", ctx, args, sid), do: wt_list(ctx, args, sid)
  defp hub_op("land", ctx, args, sid), do: wt_land(ctx, args, sid)
  defp hub_op("land_status", ctx, args, _sid), do: wt_land_status(ctx, args)
  defp hub_op("adopt", ctx, args, sid), do: wt_adopt(ctx, args, sid)
  defp hub_op("merge", ctx, args, sid), do: wt_merge(ctx, args, sid)
  defp hub_op("sweep", ctx, args, sid), do: wt_sweep(ctx, args, sid)
  defp hub_op("prune", ctx, args, sid), do: wt_prune(ctx, args, sid)
  defp hub_op("remove", ctx, args, sid), do: wt_remove(ctx, args, sid)

  defp hub_op(_op, _ctx, _args, _sid),
    do: Util.fail("invalid_args", "op: create|commit|diff|list|land|land_status|merge|remove")

  defp wt_create(ctx, args, sid) do
    cwd = ctx[:cwd] || File.cwd!()
    dir = if args["repo"], do: Path.expand(to_string(args["repo"]), cwd), else: cwd

    w =
      Lifecycle.create(ctx, %{
        name: Util.s(args["name"]),
        base: args["base"],
        purpose: args["purpose"],
        owner: sid,
        cwd: dir
      })

    path = w["path"]

    {"Worktree #{w["name"]} created at #{path} (repo #{w["repo"]}) on branch #{w["branch"]} (base #{Util.short(w["base_commit"])}). It is writable now (no restart): cd #{path} and edit/test there; node_modules, deps and hub/.pixi are linked.#{if w["seeding"], do: " _build is being seeded from a prebuilt build in the background (a few seconds): wait until #{path}/_build/.polianka-seeding is gone before mix compile/test.", else: ""}#{Changes.based_text(w["based_on"])} Commit with hub_worktree{op:\"commit\", name:\"#{w["name"]}\", message}, and when tests pass hub_worktree{op:\"land\", name:\"#{w["name"]}\", tests:\"<what you ran>\"}.",
     w}
  end

  defp wt_commit(ctx, args, sid) do
    name = Util.s(args["name"])
    mine(ctx, name)
    r = Changes.commit(ctx, name, args["message"], sid)
    skip = if r.skipped == [], do: "", else: " Left out untracked tool dirs: #{Enum.join(r.skipped, ", ")}."

    {if(r.sha,
       do: "Committed #{Util.short(r.sha)} on #{name} (#{r.diff_files} files, #{r.diff_lines} lines vs base).",
       else: "Nothing to commit in #{name}."
     ) <> skip <> Changes.overlap_text(r.overlaps), Util.smap(r)}
  end

  defp wt_diff(ctx, args, _sid) do
    r = Changes.diff(ctx, Util.s(args["name"]), args["base"])

    {"#{r.files} files, #{r.lines} lines#{if r.truncated, do: " (truncated; full diff at #{r.path})", else: ""}\n#{r.text}",
     %{"files" => r.files, "lines" => r.lines, "truncated" => r.truncated, "path" => r.path}}
  end

  defp wt_list(ctx, _args, _sid) do
    {xs, timing} = Changes.list_timed(ctx)

    text =
      if xs == [],
        do: "no worktrees",
        else:
          Enum.map_join(xs, "\n", fn w ->
            "#{w["name"]} [#{w["purpose"]}] #{w["branch"]} owner #{w["owner"] || "-"}#{if w["state"], do: " · #{w["state"]}", else: ""}#{if w["present"], do: "", else: " · missing"}"
          end)

    still = for r <- timing["repos"], r["source"] in ["pending", "failed"], do: r["repo"]

    text =
      if still == [],
        do: text,
        else: text <> "\n(no snapshot yet, git still reading or failed: #{Enum.join(still, ", ")}; list again shortly)"

    {text, %{"worktrees" => xs, "timing" => timing}}
  end

  defp wt_land(ctx, args, sid) do
    name = Util.s(args["name"])
    repo = args["repo"]
    mine(ctx, name, repo)
    LandCheck.commit_gate!(ctx, name)
    LandCheck.caller_check!(ctx, args["check"])

    land_or_queued(ctx, name, args, sid, repo, fn r ->
      if f = ctx[:on_landed], do: Util.safe(fn -> f.(Map.merge(r, %{name: name, tests: args["tests"], node: sid})) end)

      {"Landed #{name} on #{r.main}: #{Util.short(r.sha)} (#{r.commits} commit#{Util.pl(r.commits)}, #{r.files} files, #{r.lines} lines)#{if r.checked, do: "; your check passed after the rebase", else: ""}. The worktree is removed. The manager deploys main (hub_action deploy #{Util.short(r.sha)}); say it is landed in your report.",
       Util.smap(r)}
    end)
  end

  # entry E: with the topic's land switch "new" on its topic node the land is a `land` request the runner merges
  # (Worktree.LandRequest); otherwise, or when the records write fails, it lands here as before
  defp land_or_queued(ctx, name, args, node, only, landed) do
    {tests, check} = {args["tests"], args["check"]}

    case Polianka.Tools.Worktree.LandRequest.land(ctx, name, tests, check, node, only) do
      :old ->
        landed.(Land.land(ctx, name, tests, check, node, only))

      {:ok, r} ->
        landed.(r)

      {:pending, rep} ->
        {"Land of #{name} is queued as request land:#{rep.id} (#{rep.state}#{if rep[:reason], do: ", " <> to_string(rep.reason), else: ""}); it has not finished yet. Check it with hub_worktree{op:\"land_status\", name:\"#{name}\"}.",
         %{"request" => rep.id, "state" => rep.state}}
    end
  end

  defp wt_land_status(ctx, args) do
    {text, rec} = LandJobs.status(ctx.topic, Util.s(args["name"]), Util.s(args["handle"]))
    {text, Util.smap(rec)}
  end

  defp wt_adopt(ctx, args, sid) do
    r = Land.adopt(ctx, %{name: Util.s(args["name"]), purpose: args["purpose"], owner: sid, cwd: args["cwd"]})
    w = r.w

    {"Adopted the release checkout's uncommitted work into #{w["name"]} (a new tree at #{w["path"]} on #{w["branch"]}, base #{Util.short(w["base_commit"])}): #{if r.tracked, do: "tracked diff applied", else: "no tracked diff"}, #{length(r.untracked)} untracked file#{Util.pl(length(r.untracked))} copied. The release checkout is unchanged. Commit there with hub_worktree{op:\"commit\", name:\"#{w["name"]}\", message}.",
     w |> Map.put("untracked", r.untracked) |> Map.put("tracked", r.tracked)}
  end

  defp wt_merge(ctx, args, sid) do
    into = Util.s(args["into"] || args["name"])

    w =
      Enum.find(Trees.load(ctx), &(&1["name"] == into or &1["branch"] == into)) ||
        Util.fail(
          "refused",
          "into must be one of your worktrees (name or branch), e.g. hub_worktree{op:\"merge\", from:\"main\", into:\"<worktree>\"}; merging into main is hub_worktree{op:\"land\"}, other targets are the manager's hub_git merge"
        )

    mine(ctx, w["name"])
    LandCheck.caller_check!(ctx, args["check"])

    merge_recorded(ctx, w["name"], Util.s(args["from"]), fn ->
      r =
        MergeLoop.merge(ctx, %{
          from: Util.s(args["from"]),
          into: w["name"],
          strategy: args["strategy"],
          message: args["message"],
          tests: args["tests"],
          check: args["check"],
          repo: nil,
          node: sid
        })

      if r.noop do
        {"#{w["name"]} already contains #{r.from}: nothing to merge.", Util.smap(r)}
      else
        {"Merged #{r.from} into #{w["name"]} (#{r.strategy}): #{Util.short(r.before)} → #{Util.short(r.sha)}, #{r.commits} commit#{Util.pl(r.commits)}, #{r.files} files, #{r.lines} lines#{if r.checked, do: "; your check passed on the result", else: ""}. Your worktree is updated#{if r.checked_out_at, do: "", else: " (ref only)"}; run your tests again, commit if needed, then land.",
         Util.smap(r)}
      end
    end)
  end

  defp wt_sweep(ctx, _args, _sid) do
    r = Sweep.sweep(ctx)
    {r.text, %{"plan" => r.plan, "argv" => r.argv, "cwd" => r.cwd, "paths" => r.paths, "offered" => r.offered}}
  end

  # a dry run of the periodic prune: lists the stale trees it would remove; deletes only follow the config
  defp wt_prune(ctx, _args, _sid) do
    if ctx[:role] != "manager",
      do:
        Util.fail(
          "manager_only",
          "hub_worktree prune is the manager's: it lists the stale trees a prune run would remove"
        )

    r = Polianka.Worktrees.Prune.run(repos: Polianka.Tools.Worktree.Trees.known_repos(ctx), apply: false)
    stale = for x <- r.rows, x.verdict == :prune, do: prune_row(x)
    kept = Enum.count(r.rows, &(&1.verdict == :keep))

    lines = Enum.map_join(stale, "\n", fn x -> "  #{x["repo"]}  #{x["name"]}  idle #{x["idle_days"]} d" end)

    text =
      "Dry run: #{length(stale)} stale worktrees would be pruned, #{kept} kept. Plan: #{r.plan}" <>
        if(stale == [], do: "", else: "\n" <> lines)

    {text, %{"plan" => r.plan, "prune" => stale, "kept" => kept}}
  end

  defp prune_row(x) do
    %{
      "repo" => Path.basename(x.repo),
      "name" => x.name,
      "branch" => x.branch,
      "path" => x.path,
      "idle_days" => if(x.idle_days, do: Float.round(x.idle_days * 1.0, 1)),
      "reason" => x.reason
    }
  end

  defp wt_remove(ctx, args, sid) do
    name = Util.s(args["name"])
    w = mine(ctx, name)

    # on the topic node a `prune` request the runner removes (Worktree.PruneRequest); the hub removes here
    case Polianka.Tools.Worktree.PruneRequest.remove(ctx, w, sid, args["reason"]) do
      :direct ->
        removed(name, Lifecycle.remove(ctx, name, false, sid, args["reason"]))

      {:ok, r} ->
        removed(name, r)

      {:pending, rep} ->
        {"Removal of #{name} is queued as request prune:#{rep.id} (#{rep.state}); it has not finished yet.",
         %{"request" => rep.id, "state" => rep.state}}
    end
  end

  defp removed(name, r) do
    cond do
      r.removed ->
        {"Worktree #{name} removed#{if r.branch_deleted, do: " (branch deleted)", else: " (branch kept)"}.",
         Util.smap(r)}

      Map.get(r, :delete_error) ->
        # the delete failed after the decision to remove: report the reason, do not retry
        {"Worktree #{name} was not removed: #{r.delete_error}.",
         %{"removed" => false, "delete_error" => r.delete_error}}

      true ->
        files = Map.get(r, :files, [])

        {"Worktree #{name} has uncommitted work (#{Enum.join(Enum.take(files, 4), ", ")}); it was not removed. Commit what you want to keep (hub_worktree commit), or ask Lili to confirm deleting it.",
         %{"removed" => false, "dirty" => true, "files" => files}}
    end
  end

  defp mine(ctx, name, repo \\ nil) do
    w = Trees.must(ctx, name, repo)
    o = w["owner"]

    ok =
      manager?(ctx) or o in [nil, ctx.session_id] or o in List.wrap(ctx[:lineage]) or
        (is_function(ctx[:descendant?], 1) and ctx.descendant?.(o) == true)

    unless ok, do: Util.fail("refused", "worktree #{name} belongs to #{o}")
    w
  end

  # Public API kept here; the work lives in the Polianka.Tools.Worktree.* modules.
  defdelegate root(ctx), to: Polianka.Tools.Worktree.Trees
  defdelegate wt_dir(repo), to: Polianka.Tools.Worktree.Trees
  defdelegate load(ctx), to: Polianka.Tools.Worktree.Trees
  defdelegate project_roots(ctx), to: Polianka.Tools.Worktree.Trees
  defdelegate create(ctx, a), to: Polianka.Tools.Worktree.Lifecycle
  defdelegate build_source(repo), to: Polianka.Tools.Worktree.Lifecycle
  defdelegate seed_build(repo, path), to: Polianka.Tools.Worktree.Lifecycle
  defdelegate do_seed(src, dst), to: Polianka.Tools.Worktree.Lifecycle
  defdelegate link_deps(repo, path), to: Polianka.Tools.Worktree.Lifecycle
  defdelegate tree_build_root(), to: Polianka.Tools.Worktree.Lifecycle
  defdelegate build_root_path(), to: Polianka.Tools.Worktree.Lifecycle
  defdelegate commit(ctx, name, message, node), to: Polianka.Tools.Worktree.Changes
  defdelegate commit_skip(), to: Polianka.Tools.Worktree.Changes
  defdelegate untracked_tool_dirs(path), to: Polianka.Tools.Worktree.Changes
  defdelegate git_write_dirs(repo, topic), to: Polianka.Tools.Worktree.Changes
  defdelegate diff(ctx, name, base), to: Polianka.Tools.Worktree.Changes
  defdelegate dirty_files(path, timeout \\ 60_000), to: Polianka.Tools.Worktree.Changes
  defdelegate list(ctx), to: Polianka.Tools.Worktree.Changes
  defdelegate land_owner_dead?(lock), to: Polianka.Tools.Worktree.Trees
  defdelegate land(ctx, name, tests, check, node, repo \\ nil), to: Polianka.Tools.Worktree.Land
  defdelegate adopt(ctx, a), to: Polianka.Tools.Worktree.Land
  defdelegate merge(ctx, a), to: Polianka.Tools.Worktree.MergeLoop
  defdelegate sweep(ctx), to: Polianka.Tools.Worktree.Sweep
  defdelegate remove(ctx, name, force, node, reason), to: Polianka.Tools.Worktree.Lifecycle
  defdelegate git_read(ctx, args), to: Polianka.Tools.Worktree.GitTool
  defdelegate git_not_ro(args), to: Polianka.Tools.Worktree.GitTool
  defdelegate parse_shortstat(s), to: Polianka.Tools.Worktree.Util
  defdelegate slug?(s, max), to: Polianka.Tools.Worktree.Util
  defdelegate detail(arg1), to: Polianka.Tools.Worktree.Util
end
