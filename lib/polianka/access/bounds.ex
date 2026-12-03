defmodule Polianka.Access.Bounds do
  @moduledoc """
  A topic's access bounds: everything Lili has granted the topic (approved project roots, its
  folder, and job hosts granted for it). Every session launches inside the whole of it
  (`launch_access/6`), whatever its mode (managers stay read-only), so nothing inside the bounds is ever requested,
  carded, or needs a relaunch.

  Pure over its inputs (roots come from `Polianka.ProjectRoots`), so it is testable without a
  running hub. See `docs/access.md`.
  """
  @doc """
  The access a session launches with: its declared access plus the topic bounds, the same for every
  mode and role except managers and the topic root, which stay read-only (Lili 02:29Z). `bounds[:roots]` are the approved project roots,
  `troot` the topic folder, `bounds[:job_hosts]` the job grants, `cwd` the session's folder (its
  default write). Commit and network are always on; credentials stay as declared.
  Entries are absolute; the declared entries keep their spelling (relative ones resolve against
  the session's cwd later).
  """
  def launch_access(declared, _mode, role, bounds, troot \\ nil, cwd \\ nil)

  def launch_access(declared, _mode, role, _bounds, _troot, _cwd) when role in ["manager", "root"],
    do: if(is_map(declared), do: declared, else: %{})

  def launch_access(declared, _mode, _role, bounds, troot, cwd) do
    declared = if is_map(declared), do: declared, else: %{}
    roots = List.wrap(bounds[:roots]) ++ List.wrap(troot && Polianka.Fs.dir?(to_string(troot)) && troot)
    roots = roots |> Enum.filter(&is_binary/1) |> Enum.uniq()
    # a declared write list replaces the default (the session's cwd), so keep the cwd in it
    writes = Enum.uniq(declared_writes(declared["write"], cwd) ++ Enum.map(roots, &Path.join(&1, "**")))

    declared
    |> Map.put("write", writes)
    |> Map.put("commit", true)
    |> Map.put("network", "on")
    |> Map.put("jobs", true)
    |> Map.put("job_hosts", Enum.uniq(List.wrap(declared["job_hosts"]) ++ List.wrap(bounds[:job_hosts])))
  end

  defp declared_writes(l, cwd) when is_list(l), do: l ++ List.wrap(cwd)
  defp declared_writes(s, cwd) when is_binary(s) and s != "", do: [s | List.wrap(cwd)]
  defp declared_writes(_, cwd), do: List.wrap(cwd)

  @doc """
  The bounds a topic's first Start card proposes (Rule 3): the topic folder, plus the folder of
  every absolute (or folder-relative) write/data_write entry of the start's access that lies
  outside it. Each is a valid project root (`ProjectRoots.validate/1`); nothing else is proposed.
  """
  def proposed(folder, access) do
    access = if is_map(access), do: access, else: %{}
    base = if is_binary(folder) and String.starts_with?(folder, "/"), do: Path.expand(folder)
    entries = List.wrap(access["write"]) ++ List.wrap(access["data_write"])

    extra =
      for e <- entries,
          is_binary(e),
          d = Polianka.ProjectRoots.glob_dir(e, base),
          d != nil,
          not (base && Polianka.PathSafe.under?(d, base)),
          do: d

    for p <- List.wrap(base) ++ extra, {:ok, v} <- [Polianka.ProjectRoots.validate(p)], uniq: true, do: v
  end

  @doc "Bounds map for a topic from its approved roots (`ProjectRoots.for_topic/1`) and job hosts."
  def of_topic(topic, opts \\ []) do
    roots =
      try do
        if is_binary(topic), do: Polianka.ProjectRoots.for_topic(topic), else: []
      rescue
        _ -> []
      end

    %{roots: roots, job_hosts: List.wrap(opts[:job_hosts])}
  end
end
