defmodule Polianka.Access.Judge do
  @moduledoc """
  Judges an access request against the one enforced record (`Polianka.Access`), not against the
  words of an earlier request: a path the session can already write is covered whatever its
  spelling (relative to the session's cwd, a /home path that is a symlink to /groups, a glob).

  Pure: no file writes. `add` is the parsed request (`"write"`, `"data_write"`, `"job_hosts"`,
  `"commit"`, `"jobs"`, `"network"`); `rec` an access record (`Access.of_row/1`).
  """
  alias Polianka.Access
  alias Polianka.Access.Policy

  @doc """
  The record to judge a session's request against: its running record (`effective_access`, what the
  sandbox enforces) when the row has one, else `Polianka.Access.Policy.effective_map/2` of its declared
  access (`Access.of_row/1` derives it there).
  """
  def running(row, declared \\ nil) do
    row = if declared, do: Map.put(row, "access", declared), else: row
    Access.of_row(row)
  end

  @doc "`add` with every path entry spelled canonically (absolute, symlinks resolved, globs folded to their folder)."
  def canon_add(add, cwd) do
    add
    |> Map.update("write", [], &canon_list(&1, cwd))
    |> Map.update("data_write", [], &canon_list(&1, cwd))
  end

  defp canon_list(l, cwd), do: l |> List.wrap() |> Enum.map(&(Access.canon(&1, cwd) || &1)) |> Enum.uniq()

  @doc """
  The part of `add` the record does not already allow, as an add map (covered entries removed).
  `cur` (the declared access) also counts: an entry listed there is covered.
  """
  def missing(rec, add, cwd, cur \\ %{}) do
    cur_w = canon_list(cur["write"] || [], cwd)
    cur_d = canon_list(cur["data_write"] || [], cwd)
    cur_hosts = cur["job_hosts"] || []

    # entries keep the spelling the session used (cards show it); only the judgement is canonical
    keep = fn list, ok? ->
      for e <- List.wrap(list), c = Access.canon(e, cwd) || e, not ok?.(c), do: e
    end

    %{
      "write" => keep.(add["write"], &(&1 in cur_w or Access.covers?(rec, &1, :delete))),
      "data_write" => keep.(add["data_write"], &(&1 in cur_d or &1 in cur_w or Access.covers?(rec, &1, :write))),
      "job_hosts" => Enum.reject(add["job_hosts"] || [], &(&1 in cur_hosts or &1 in (rec["job_hosts"] || []))),
      "commit" => add["commit"] == true and rec["commit"] != true and cur["commit"] != true,
      "jobs" => add["jobs"] == true and rec["jobs"] != true and cur["jobs"] != true,
      "network" => net_missing(rec, cur, add["network"])
    }
  end

  defp net_missing(_, _, nil), do: nil

  defp net_missing(rec, cur, want) do
    have = Enum.max([Policy.rank(rec["network"]), Policy.rank(cur["network"])])
    if Policy.rank(want) > have, do: want
  end

  @doc "Is nothing of `add` missing?"
  def covered?(m),
    do:
      (m["write"] || []) == [] and (m["data_write"] || []) == [] and (m["job_hosts"] || []) == [] and
        m["commit"] != true and m["jobs"] != true and m["network"] == nil

  @doc "One plain line per requested entry saying why the record already allows it."
  def explain(rec, add, cwd) do
    add = canon_add(add, cwd)

    for(p <- add["write"] || [], do: "#{p}: writable#{why_path(rec, p)}") ++
      for(p <- add["data_write"] || [], do: "#{p}: writable (no delete)#{why_path(rec, p)}") ++
      if(add["commit"] == true, do: ["commits: allowed"], else: []) ++
      if(add["network"], do: ["network #{add["network"]}: allowed (yours is #{rec["network"]})"], else: []) ++
      if(add["jobs"] == true, do: ["jobs: allowed"], else: []) ++
      for(h <- add["job_hosts"] || [], do: "job host #{h}: allowed")
  end

  defp why_path(rec, p) do
    root = Enum.find(Access.writable(rec), &Polianka.Guard.Paths.inside?(p, &1))
    if root && root != p, do: " (under #{root})", else: ""
  end
end
