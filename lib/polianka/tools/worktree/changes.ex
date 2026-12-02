defmodule Polianka.Tools.Worktree.Changes do
  @moduledoc """
  Commit, diff and list of worktrees: what a tree holds and whether it is dirty.
  """

  alias Polianka.Access.GitDirs
  alias Polianka.Persist.Raw
  alias Polianka.Tools.Worktree.{Scan, Trees}
  alias Polianka.Tools.Worktree.Util
  alias Polianka.Worktrees.Dirty
  alias Polianka.Worktrees.Git
  alias Polianka.Worktrees.State

  require Logger

  @commit_skip ~w(.mixhome .mix .hex .cache .pixi .elixir_ls .venv .npm node_modules _build _build_lead deps
                  __pycache__ var/build var/mix var/hex var/wt)
  @diff_cap 200 * 1024

  # ------------------------------------------------------------------ commit / diff / list

  @doc false
  def commit(ctx, name, message, node) do
    w = Trees.must(ctx, name)

    msg =
      case String.trim(to_string(message || "")) do
        "" -> "Save work in progress"
        m -> m
      end

    skipped = untracked_tool_dirs(w["path"])
    Util.gitok!(w["path"], ["add", "-A", "--", "." | Enum.map(skipped, &":(exclude,literal,top)#{&1}")], "git_failed")

    case Git.code(w["path"], ["diff", "--cached", "--quiet"]) do
      {:ok, 0, _} ->
        st = stats(w, w["base_commit"])
        %{sha: nil, diff_lines: st.lines, diff_files: st.files, nothing: true, skipped: skipped, overlaps: []}

      _ ->
        commit_staged(ctx, w, msg, node, skipped)
    end
  end

  defp commit_staged(ctx, w, msg, node, skipped) do
    name = w["name"]

    case Git.run(w["path"], ["commit", "-q", "--no-verify", "-m", msg], timeout: 120_000) do
      {:ok, _} -> :ok
      {:error, e} -> Util.fail("commit_failed", "git commit failed in #{name}: #{Util.detail(e)}")
    end

    sha = Util.gitok!(w["path"], ["rev-parse", "HEAD"])
    s = Util.shortstat(w["path"], [w["base_commit"], "HEAD"])
    ent = Map.merge(w, %{"last_commit" => sha, "diff_lines" => s.ins + s.del, "diff_files" => s.files})
    Util.safe(fn -> Polianka.Worktrees.Dirty.refresh(w["path"]) end)

    Trees.emit(
      ctx,
      node || w["owner"],
      Trees.payload(ent, "committed", %{"sha" => sha}),
      "worktree #{name} committed #{String.slice(sha, 0, 8)}"
    )

    %{
      sha: sha,
      diff_lines: ent["diff_lines"],
      diff_files: ent["diff_files"],
      skipped: skipped,
      overlaps: overlaps(ctx, Trees.repo_of(ctx, w), w["branch"])
    }
  end

  # untracked tool state never goes into a commit: an untracked dir named in @commit_skip
  # (by basename, or by repo-relative path for entries with a slash) or any untracked dot-dir,
  # at any depth below an untracked dir too. Tracked files in such dirs are committed as usual.
  @doc false
  def commit_skip, do: @commit_skip

  @doc "Untracked dirs (and dep symlinks) of a worktree that commit leaves out (repo-relative, no trailing slash)."
  def untracked_tool_dirs(path) do
    case Git.run(path, ["ls-files", "-z", "--others", "--exclude-standard", "--directory"], timeout: 120_000) do
      {:ok, o} ->
        for e <- String.split(o, <<0>>, trim: true),
            p = String.trim_trailing(e, "/"),
            x <- skip_walk(path, p, String.ends_with?(e, "/"), 0),
            do: x

      _ ->
        []
    end
  end

  defp skip_walk(root, rel, dir?, depth) do
    base = Path.basename(rel)

    cond do
      base in @commit_skip or rel in @commit_skip ->
        [rel]

      dir? and String.starts_with?(base, ".") ->
        [rel]

      dir? and depth < 6 ->
        case File.ls(Path.join(root, rel)) do
          {:ok, l} ->
            for c <- Enum.sort(l),
                r = Path.join(rel, c),
                a = Path.join(root, r),
                match?({:ok, %{type: :directory}}, File.lstat(a)),
                x <- skip_walk(root, r, true, depth + 1),
                do: x

          _ ->
            []
        end

      true ->
        []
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
      [Path.join(g, "worktrees") | GitDirs.branch_dirs(g, GitDirs.branch_prefix(topic))]
    else
      []
    end
  end

  # git with a throwaway index that has the whole working tree staged (untracked included)
  defp with_full_index(w, fun) do
    idx = Util.gitok!(w["path"], ["rev-parse", "--git-path", "index"]) |> Path.expand(w["path"])
    tmp = Path.join(System.tmp_dir!(), "pk-wt-index-#{System.unique_integer([:positive])}")

    try do
      if File.exists?(idx), do: Raw.copy!(:scratch, idx, tmp)
      env = [{"GIT_INDEX_FILE", tmp}]

      case Git.run(w["path"], ["add", "-A"], env: env, timeout: 120_000) do
        {:ok, _} -> fun.(env)
        {:error, e} -> Util.fail("git_failed", Util.detail(e))
      end
    after
      File.rm(tmp)
    end
  end

  # A caller-supplied base is a revision, never an option: `--output=<file>` or `--ext-diff` would
  # write files or run commands. Resolve it to a commit sha and hand git only that.
  @doc false
  def resolve_base(w, nil), do: w["base_commit"]

  def resolve_base(w, base) when is_binary(base) do
    if base == "" or String.starts_with?(base, "-") or String.contains?(base, ["\n", "\0"]) do
      Util.fail("bad_base", "base must be a commit, branch or tag name, not #{inspect(base)}")
    end

    case Git.run(w["path"], ["rev-parse", "--verify", "--quiet", "--end-of-options", base <> "^{commit}"]) do
      {:ok, o} -> String.trim(o)
      {:error, _} -> Util.fail("bad_base", "base #{inspect(base)} does not name a commit in this repository")
    end
  end

  def resolve_base(_w, base), do: Util.fail("bad_base", "base must be a string, got #{inspect(base)}")

  defp stats(w, base) do
    with_full_index(w, fn env ->
      {:ok, o} = Git.run(w["path"], ["diff", "--cached", "--shortstat", base], env: env, timeout: 120_000)

      s = Util.parse_shortstat(o)
      %{lines: s.ins + s.del, files: s.files}
    end)
  end

  @doc false
  def diff(ctx, name, base) do
    w = Trees.must(ctx, name)
    base = resolve_base(w, base)

    text =
      with_full_index(w, fn env ->
        case Git.run(w["path"], ["diff", "--cached", "--binary", base], env: env, timeout: 120_000) do
          {:ok, o} -> o
          {:error, e} -> Util.fail("git_failed", Util.detail(e))
        end
      end)

    st = stats(w, base)
    bytes = byte_size(text)

    if bytes <= @diff_cap do
      %{text: text, bytes: bytes, truncated: false, path: nil, lines: st.lines, files: st.files}
    else
      out = Path.join([Trees.dev(ctx), "sessions", to_string(w["owner"] || "root"), "wt-#{w["name"]}.diff"])
      File.mkdir_p!(Path.dirname(out))
      Raw.write!(:export, out, text)

      %{
        text: binary_part(text, 0, 8000) <> "\n… (#{bytes} bytes; full diff in #{out})\n",
        bytes: bytes,
        truncated: true,
        path: out,
        lines: st.lines,
        files: st.files
      }
    end
  end

  @doc "Uncommitted paths (porcelain, incl. untracked) of a worktree path."
  def dirty_files(path, timeout \\ 60_000) do
    case Git.run(path, ["status", "--porcelain=v1", "-z", "--untracked-files=all"], timeout: timeout) do
      {:ok, o} -> parse_porcelain(String.split(o, <<0>>), [])
      _ -> []
    end
  end

  # pathspecs per git call: a long landed list is split so it never exceeds the argv limit
  @status_batch 500

  @doc """
  Uncommitted paths (porcelain, incl. untracked) among `paths` only. git's scan is limited to those paths, so a
  release checkout with many files costs no more than the paths asked about. The paths go in batches of #{@status_batch}.
  If a batch fails, the full scan answers instead, so a failure never reads as clean. An empty list runs no git at
  all (an empty pathspec would scan the whole tree).
  """
  def dirty_paths(_path, []), do: []

  def dirty_paths(path, paths) do
    batches = Enum.map(Enum.chunk_every(paths, @status_batch), &status_batch(path, &1))

    if Enum.all?(batches, &match?({:ok, _}, &1)) do
      batches |> Enum.flat_map(fn {:ok, list} -> list end) |> Enum.uniq()
    else
      dirty_files(path)
    end
  end

  defp status_batch(path, batch) do
    spec = Enum.map(batch, &(":(literal)" <> &1))

    case Git.run(path, ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--" | spec], timeout: 60_000) do
      {:ok, o} -> {:ok, parse_porcelain(String.split(o, <<0>>), [])}
      _ -> :error
    end
  end

  defp parse_porcelain([], acc), do: Enum.reverse(acc)
  defp parse_porcelain([e | rest], acc) when byte_size(e) < 4, do: parse_porcelain(rest, acc)

  defp parse_porcelain([<<x, _, _, f::binary>> | rest], acc) when x in [?R, ?C],
    do: parse_porcelain(Enum.drop(rest, 1), [f | acc])

  defp parse_porcelain([<<_, _, _, f::binary>> | rest], acc), do: parse_porcelain(rest, [f | acc])

  @doc false
  def git_worktrees(repo) do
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

      _ ->
        []
    end
  end

  # hub_worktree list: the derived trees; present = the folder exists; dirty = the cached untracked-file scan
  # (Polianka.Worktrees.Dirty, one background scan per tree). No git status per tree in this call.
  # First-layout trees (`pe/` branches under `var/worktrees`) follow, read-only, as old_layout.
  # Rows for hub_worktree list, and timings (ms): scan (known repos, per repo snapshot and rows),
  # stat (is each tree dir present), merge (dirty flag, state, old layout). Logged once per call.
  @doc false
  def list(ctx), do: ctx |> list_timed() |> elem(0)

  @doc false
  def list_timed(ctx) do
    t0 = System.monotonic_time(:microsecond)
    {scanned, scan_timing} = Scan.scan_timed(ctx, nil, :list)
    t1 = System.monotonic_time(:microsecond)
    {stat_us, present} = :timer.tc(fn -> presence(scanned) end)
    t2 = System.monotonic_time(:microsecond)

    rows = merge_rows(scanned, present)
    t3 = System.monotonic_time(:microsecond)

    timing =
      Map.merge(scan_timing, %{
        "total_ms" => ms(t3 - t0),
        "scan_ms" => ms(t1 - t0),
        "stat_ms" => ms(stat_us),
        "merge_ms" => ms(t3 - t2),
        "owned" => map_size(present)
      })

    log_timing(timing, length(scanned))
    {rows, timing}
  end

  defp merge_rows(scanned, present) do
    Enum.flat_map(scanned, fn {repo, rows, all, legacy} ->
      Enum.map(rows, fn w ->
        p = Map.get(present, w["path"], false)
        w = Map.merge(w, %{"present" => p, "dirty" => p and dirty_cached?(w["path"])})
        Map.put(w, "state", State.state_of(w))
      end) ++ State.old_layout(repo, all, legacy)
    end)
  end

  defp log_timing(timing, repos) do
    Logger.info(
      "worktree list in #{timing["total_ms"]} ms: known repos #{timing["known_repos_ms"]} ms, " <>
        "scan #{timing["scan_ms"]} ms, stat #{timing["stat_ms"]} ms, merge #{timing["merge_ms"]} ms, " <>
        "#{timing["owned"]} owned trees in #{repos} repos (" <>
        Enum.map_join(timing["repos"], ", ", &"#{&1["repo"]} #{&1["source"]} #{&1["snapshot_ms"]}+#{&1["rows_ms"]} ms") <>
        ")"
    )
  end

  defp presence(scanned) do
    for {_repo, rows, _all, _legacy} <- scanned, w <- rows, into: %{}, do: {w["path"], File.exists?(w["path"])}
  end

  defp ms(us), do: div(us, 1000)

  defp dirty_cached?(path) do
    match?({:ok, [_ | _], _}, Dirty.untracked(path))
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @doc false
  def conflict_list(dir) do
    case Git.run(dir, ["diff", "--name-only", "--diff-filter=U"]) do
      {:ok, o} -> String.split(o, "\n", trim: true)
      _ -> []
    end
  end

  @doc false
  def conflict_files(dir) do
    case conflict_list(dir) do
      [] -> "some files"
      xs -> Enum.join(xs, ", ")
    end
  end

  # the unlanded trees of a repo: polianka/wt/* branches that main does not contain
  defp unlanded_trees(repo) do
    case Git.run(repo, ["for-each-ref", "--format=%(refname:short) %(objectname)", "refs/heads/polianka/wt/"],
           timeout: 30_000
         ) do
      {:ok, o} ->
        merged = Trees.snapshot(repo).merged

        o
        |> String.split("\n", trim: true)
        |> Enum.map(&String.split(&1, " ", parts: 2))
        |> Enum.reject(fn [name, sha] -> MapSet.member?(merged, {name, sha}) end)
        |> Enum.map(fn [name, _sha] -> name end)

      _ ->
        []
    end
  end

  # the files a tree branch changes on top of main (committed changes only), cached per branch tip and main tip
  defp branch_files(repo, main, branch) do
    tip = ref_sha(repo, "refs/heads/" <> branch)
    mt = ref_sha(repo, "refs/heads/" <> main)
    key = {__MODULE__, :files, repo, branch}
    cached = :persistent_term.get(key, nil)

    cond do
      is_nil(tip) or is_nil(mt) ->
        []

      match?({^tip, ^mt, _}, cached) ->
        elem(cached, 2)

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
      {:ok, o} ->
        case String.trim(o) do
          "" -> nil
          sha -> sha
        end

      _ ->
        nil
    end
  end

  # committed files this tree shares with the other unlanded trees of its repo (rule 4: warn early)
  defp overlaps(ctx, repo, branch) do
    case Trees.main_branch(repo) do
      nil ->
        []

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

  @doc false
  def overlap_text(ovs) do
    Enum.map_join(ovs, "", fn o -> " Also changed in unlanded tree #{o["tree"]}: #{Enum.join(o["files"], ", ")}." end)
  end

  defp tree_label(branch, topic) do
    own = "polianka/wt/#{topic}/"

    if String.starts_with?(branch, own),
      do: String.replace_prefix(branch, own, ""),
      else: String.replace_prefix(branch, "polianka/wt/", "")
  end

  # a tree based on another unlanded tree carries that tree's changes, so it lands after that tree
  @doc false
  def based_on_tree(ctx, repo, base) do
    br = base |> to_string() |> String.replace_prefix("refs/heads/", "")
    main = Trees.main_branch(repo)

    if main && String.starts_with?(br, "polianka/wt/") && br in unlanded_trees(repo),
      do: %{"tree" => tree_label(br, ctx[:topic]), "branch" => br, "files" => branch_files(repo, main, br)}
  end

  @doc false
  def based_text(nil), do: ""

  def based_text(b) do
    " Based on unlanded tree #{b["tree"]}, which changes #{Enum.join(b["files"], ", ")}: land that tree first; this one lands after it."
  end
end
