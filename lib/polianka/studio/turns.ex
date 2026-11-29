defmodule Polianka.Studio.Turns do
  @moduledoc """
  C29 (TS build/turns.ts + runtime/studiort.ts `end`): studio turn checkpoints. `begin/1` snapshots
  the working tree (tracked + untracked non-ignored files <= 2 MB, outside dev/ and .pi/) into a tree
  through a temporary index; `finish/3` snapshots again, keeps both as commits under
  `refs/polianka/studio/<node>/<n>` and returns the `studio.turn{op:"changed"}` payload (the
  changed-files chip), or nil when nothing changed; `undo/3` restores the last turn's files. Never touches HEAD, branches or the real index.
  """

  alias Polianka.Persist.Raw

  @untracked_max 2 * 1024 * 1024
  @keep 30
  @patch_max 60_000
  @ex [":(exclude)dev", ":(exclude).pi"]

  @doc "Open a turn: `%{before, head, at}`."
  def begin(repo), do: %{"before" => snapshot(repo), "head" => head(repo), "at" => now()}

  @doc "Close the turn opened as `open`; the `studio.turn` payload or nil."
  def finish(repo, node, %{"before" => before} = open) do
    after_ = snapshot(repo)
    head_after = head(repo)
    files = if after_ == before, do: [], else: diff_files(repo, before, after_)
    if files == [], do: nil, else: record(repo, node, open, {after_, head_after}, files)
  end

  # Keep the turn's before/after as commits under a numbered ref and build the payload.
  defp record(repo, node, %{"before" => before} = open, {after_, head_after}, files) do
    msg = fn w -> ["-m", "Checkpoint #{w} turn"] end
    bc = git!(repo, ["commit-tree", before] ++ if(open["head"], do: ["-p", open["head"]], else: []) ++ msg.("before"))

    ac =
      git!(
        repo,
        ["commit-tree", after_, "-p", bc] ++
          msg.("after") ++ if(head_after, do: ["-m", "head: #{head_after}"], else: [])
      )

    ns = list(repo, node)
    n = (List.last(ns) || 0) + 1
    ref = "refs/polianka/studio/#{node}/#{n}"
    git!(repo, ["update-ref", ref, ac])

    for old <- Enum.take(ns, max(0, length(ns) + 1 - @keep)),
        do: git(repo, ["update-ref", "-d", "refs/polianka/studio/#{node}/#{old}"])

    {p, _} = git(repo, ["diff", "--no-renames", bc, ac])
    added = Enum.sum(Enum.map(files, & &1["added"]))
    deleted = Enum.sum(Enum.map(files, & &1["deleted"]))

    %{
      "op" => "changed",
      "node" => node,
      "n" => n,
      "files" => files,
      "added" => added,
      "deleted" => deleted,
      "head_before" => open["head"],
      "head_after" => head_after,
      "commits" => head_after != nil and head_after != open["head"],
      "ref" => ref,
      "patch" => String.slice(p, 0, @patch_max),
      "truncated" => String.length(p) > @patch_max
    }
  end

  @doc """
  Undo the last recorded turn of `node` (TS build/turns.ts undo): its files go back to the
  before-snapshot (added files removed, staged changes unstaged). Refused with `conflict` when a
  file changed again since the turn, unless `force: true`. Commits made in the turn stay. The ref
  moves to `refs/polianka/studio-undone/<node>/<n>`, so the next undo takes the turn before.
  """
  def undo(repo, node, opts \\ []) do
    case List.last(list(repo, node)) do
      nil -> {:error, "not_found", "no studio turn to undo"}
      n -> undo_turn(repo, node, n, opts)
    end
  end

  defp undo_turn(repo, node, n, opts) do
    ref = "refs/polianka/studio/#{node}/#{n}"
    ac = git!(repo, ["rev-parse", ref])
    bc = git!(repo, ["rev-parse", ac <> "^"])
    {head_before, head_after} = turn_heads(repo, bc, ac)
    files = diff_files(repo, bc, ac)
    bad = for f <- files, wt_blob(repo, f["path"]) != blob(repo, ac, f["path"]), do: f["path"]

    if bad != [] and not Keyword.get(opts, :force, false) do
      {:error, "conflict", "changed again since that turn: #{Enum.join(bad, ", ")} (force to discard those edits)"}
    else
      {all, notes} = restore_files(repo, bc, files)
      kept = head_after != nil and head_after != head_before
      notes = if kept, do: notes ++ [kept_note(head_before, head_after)], else: notes
      git!(repo, ["update-ref", "refs/polianka/studio-undone/#{node}/#{n}", ac])
      git!(repo, ["update-ref", "-d", ref])
      {:ok, %{"n" => n, "files" => files, "restored" => all, "commits_kept" => kept, "notes" => notes}}
    end
  end

  # HEAD before the turn (parent of the before-commit) and after it (noted in the after-commit body).
  defp turn_heads(repo, bc, ac) do
    head_before =
      case git(repo, ["rev-parse", "-q", "--verify", bc <> "^"]) do
        {o, 0} -> String.trim(o)
        _ -> nil
      end

    {body, _} = git(repo, ["log", "-1", "--format=%B", ac])

    head_after =
      case Regex.run(~r/^head: (\w+)$/m, body) do
        [_, h] -> h
        _ -> nil
      end

    {head_before, head_after}
  end

  # Put the turn's files back to the before-snapshot; the touched paths and notes on files that could not go.
  defp restore_files(repo, bc, files) do
    {added, restore} = Enum.split_with(files, &(&1["status"] == "A"))
    restore = Enum.map(restore, & &1["path"])
    remove = Enum.map(added, & &1["path"])
    all = restore ++ remove
    if all != [] and head(repo), do: git(repo, ["reset", "-q", "--" | all])
    if restore != [], do: git!(repo, ["restore", "--source=#{bc}", "--worktree", "--" | restore])

    notes =
      for p <- remove,
          {:error, e} <- [File.rm(Path.join(repo, p)) |> ok_enoent()],
          do: "could not remove #{p}: #{inspect(e)}"

    {all, notes}
  end

  defp kept_note(head_before, head_after),
    do:
      "commits made in that turn stay in history (#{String.slice(head_before || "", 0, 8)}..#{String.slice(head_after, 0, 8)}); the files are back to their earlier text as uncommitted edits"

  defp ok_enoent({:error, :enoent}), do: :ok
  defp ok_enoent(r), do: r

  defp wt_blob(repo, p) do
    abs = Path.join(repo, p)

    if File.exists?(abs) or match?({:ok, _}, File.read_link(abs)) do
      case git(repo, ["hash-object", "--no-filters", "--", p]) do
        {o, 0} -> String.trim(o)
        _ -> nil
      end
    end
  end

  defp blob(repo, c, p) do
    case git(repo, ["rev-parse", "-q", "--verify", "#{c}:#{p}"]) do
      {o, 0} -> String.trim(o)
      _ -> nil
    end
  end

  @doc "Turn numbers recorded for `node`, ascending."
  def list(repo, node) do
    {out, _} = git(repo, ["for-each-ref", "--format=%(refname)", "refs/polianka/studio/#{node}/"])

    out
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn r ->
      case Integer.parse(Path.basename(r)) do
        {n, ""} -> [n]
        _ -> []
      end
    end)
    |> Enum.sort()
  end

  def snapshot(repo) do
    idx = Path.join(System.tmp_dir!(), "polianka-idx-#{System.unique_integer([:positive])}")
    real = git!(repo, ["rev-parse", "--path-format=absolute", "--git-path", "index"])

    try do
      if File.exists?(real), do: Raw.copy!(:scratch, real, idx)
      env = [{"GIT_INDEX_FILE", idx}, {"GIT_OPTIONAL_LOCKS", "0"}]
      if not File.exists?(idx), do: git!(repo, ["read-tree", "--empty"], env)
      git!(repo, ["add", "-u", "--", "." | @ex], env)
      {un, _} = git(repo, ["ls-files", "-z", "-o", "--exclude-standard", "--", "." | @ex], env)
      un = un |> String.split(<<0>>, trim: true) |> Enum.filter(&small_file?(Path.join(repo, &1)))
      for chunk <- Enum.chunk_every(un, 200), do: git!(repo, ["add", "--" | chunk], env)
      git!(repo, ["write-tree"], env)
    after
      File.rm(idx)
    end
  end

  defp small_file?(p) do
    case File.lstat(p) do
      {:ok, %{type: t, size: s}} when t in [:regular, :symlink] -> s <= @untracked_max
      _ -> false
    end
  end

  defp diff_files(repo, a, b) do
    # -z: names come back raw (NUL separated), not C-quoted, so non-ASCII or odd file names survive
    {ns, _} = git(repo, ["diff", "-z", "--no-renames", "--name-status", a, b])

    st =
      ns
      |> String.split(<<0>>, trim: true)
      |> Enum.chunk_every(2)
      |> Map.new(fn
        [s, p] -> {p, if(s == "T", do: "M", else: s)}
        [s] -> {s, "M"}
      end)

    {num, _} = git(repo, ["diff", "-z", "--no-renames", "--numstat", a, b])

    for l <- String.split(num, <<0>>, trim: true), [ad, de, p] <- [String.split(l, "\t", parts: 3)] do
      bin = ad == "-"
      %{"path" => p, "status" => st[p] || "M", "added" => int(ad), "deleted" => int(de), "binary" => bin}
    end
  end

  defp int(s),
    do:
      (case Integer.parse(s) do
         {n, _} -> n
         _ -> 0
       end)

  defp head(repo) do
    case git(repo, ["rev-parse", "-q", "--verify", "HEAD"]) do
      {o, 0} -> String.trim(o)
      _ -> nil
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp git(repo, args, env \\ []), do: System.cmd("git", args, cd: repo, env: env, stderr_to_stdout: false)

  defp git!(repo, args, env \\ []) do
    case git(repo, args, env) do
      {o, 0} -> String.trim(o)
      {o, c} -> raise "git #{Enum.join(args, " ")} failed (#{c}): #{o}"
    end
  end
end
