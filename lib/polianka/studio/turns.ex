defmodule Polianka.Studio.Turns do
  @moduledoc """
  C29 (TS build/turns.ts + runtime/studiort.ts `end`): studio turn checkpoints. `begin/1` snapshots
  the working tree (tracked + untracked non-ignored files <= 2 MB, outside dev/ and .pi/) into a tree
  through a temporary index; `finish/3` snapshots again, keeps both as commits under
  `refs/polianka/studio/<node>/<n>` and returns the `studio.turn{op:"changed"}` payload (the
  changed-files chip), or nil when nothing changed. Never touches HEAD, branches or the real index.
  """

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
    if files == [] do
      nil
    else
      msg = fn w -> ["-m", "Checkpoint #{w} turn"] end
      bc = git!(repo, ["commit-tree", before] ++ (if open["head"], do: ["-p", open["head"]], else: []) ++ msg.("before"))
      ac = git!(repo, ["commit-tree", after_, "-p", bc] ++ msg.("after"))
      ns = list(repo, node)
      n = (List.last(ns) || 0) + 1
      ref = "refs/polianka/studio/#{node}/#{n}"
      git!(repo, ["update-ref", ref, ac])
      for old <- Enum.take(ns, max(0, length(ns) + 1 - @keep)), do: git(repo, ["update-ref", "-d", "refs/polianka/studio/#{node}/#{old}"])
      {p, _} = git(repo, ["diff", "--no-renames", bc, ac])
      added = Enum.sum(Enum.map(files, & &1["added"]))
      deleted = Enum.sum(Enum.map(files, & &1["deleted"]))
      %{"op" => "changed", "node" => node, "n" => n, "files" => files, "added" => added, "deleted" => deleted,
        "head_before" => open["head"], "head_after" => head_after,
        "commits" => head_after != nil and head_after != open["head"], "ref" => ref,
        "patch" => String.slice(p, 0, @patch_max), "truncated" => String.length(p) > @patch_max}
    end
  end

  @doc "Turn numbers recorded for `node`, ascending."
  def list(repo, node) do
    {out, _} = git(repo, ["for-each-ref", "--format=%(refname)", "refs/polianka/studio/#{node}/"])
    out |> String.split("\n", trim: true)
    |> Enum.flat_map(fn r -> case Integer.parse(Path.basename(r)) do {n, ""} -> [n]; _ -> [] end end)
    |> Enum.sort()
  end

  def snapshot(repo) do
    idx = Path.join(System.tmp_dir!(), "polianka-idx-#{System.unique_integer([:positive])}")
    real = git!(repo, ["rev-parse", "--path-format=absolute", "--git-path", "index"])
    try do
      if File.exists?(real), do: File.cp!(real, idx)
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
    {ns, _} = git(repo, ["diff", "--no-renames", "--name-status", a, b])
    st = for l <- String.split(ns, "\n", trim: true), [s, p] <- [String.split(l, "\t", parts: 2)], into: %{},
             do: {p, (case s do "T" -> "M"; x -> x end)}
    {num, _} = git(repo, ["diff", "--no-renames", "--numstat", a, b])
    for l <- String.split(num, "\n", trim: true), [ad, de, p] <- [String.split(l, "\t", parts: 3)] do
      bin = ad == "-"
      %{"path" => p, "status" => st[p] || "M", "added" => int(ad), "deleted" => int(de), "binary" => bin}
    end
  end

  defp int(s), do: (case Integer.parse(s) do {n, _} -> n; _ -> 0 end)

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
