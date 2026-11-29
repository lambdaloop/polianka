defmodule Polianka.Access.Bounds do
  @moduledoc """
  A topic's access bounds: everything Lili has granted the topic (approved project roots, its
  folder, and job hosts granted for it). Sessions of a write-capable mode launch inside the
  whole of it (`launch_access/5`), so nothing inside the bounds is ever requested, carded, or
  needs a relaunch. Read-only modes (research, audit, reviewers), managers and roots keep their
  narrow access (read-only, plus scratch and worktree dirs).

  Pure over its inputs (roots come from `Polianka.ProjectRoots`), so it is testable without a
  running hub. See `docs/access.md`.
  """
  @write_modes ~w(build ops studio)

  @doc "Modes whose sessions launch with the topic's whole write bounds."
  def write_modes, do: @write_modes

  @doc """
  Does a session of `mode`/`role` launch with the topic's bounds? Not managers/roots, not
  reviewers, not a declared `write: false`.
  """
  def full_bounds?(mode, role, declared) do
    to_string(role) not in ["manager", "root", "reviewer"] and
      to_string(mode || "build") in @write_modes and
      not (is_map(declared) and Map.get(declared, "write") == false)
  end

  @doc """
  The access a session launches with: its declared access plus the topic bounds.
  `bounds[:roots]` are the approved project roots, `troot` the topic folder, `bounds[:job_hosts]`
  the job grants, `cwd` the session's folder (its default write).
  Entries are absolute; the declared entries keep their spelling (relative ones resolve against
  the session's cwd later).
  """
  def launch_access(declared, mode, role, bounds, troot \\ nil, cwd \\ nil) do
    declared = if is_map(declared), do: declared, else: %{}

    declared
    |> launch_bounds(mode, role, bounds, troot, cwd)
  end

  defp launch_bounds(declared, mode, role, bounds, troot, cwd) do
    if full_bounds?(mode, role, declared) do
      roots = List.wrap(bounds[:roots]) ++ List.wrap(troot && File.dir?(to_string(troot)) && troot)
      roots = roots |> Enum.filter(&is_binary/1) |> Enum.uniq()
      cur = declared["write"]
      # a declared write list replaces the default (the session's cwd), so keep the cwd in it
      cur = declared_writes(cur, cwd)
      writes = Enum.uniq(cur ++ Enum.map(roots, &Path.join(&1, "**")))

      declared
      |> Map.put("write", writes)
      |> Map.put("commit", declared["commit"] == true or to_string(mode || "build") in ["build", "studio"])
      |> Map.put("job_hosts", Enum.uniq(List.wrap(declared["job_hosts"]) ++ List.wrap(bounds[:job_hosts])))
    else
      declared
    end
  end

  defp declared_writes(l, _) when is_list(l), do: l
  defp declared_writes(s, _) when is_binary(s) and s != "", do: [s]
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
