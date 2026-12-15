defmodule Polianka.Topic.Ops do
  @moduledoc """
  Reversible topic operations, planned as pure data. A plan is a map with string keys. Its hash is shown in a
  dry run and must match when the change is applied, so a change never applies to a state other than the one
  previewed. Rename undo reverts the newest `topic.renamed` that is neither an undo nor already undone; the undo
  is itself a `topic.renamed` whose `payload.undo_of` names the seq it reverts, so the history keeps both.
  """

  @doc "The rename to revert, from `events` oldest first: the newest topic.renamed that is not an undo and not undone."
  def rename_undo_target(events) do
    undone = events |> Enum.map(&undo_of/1) |> Enum.reject(&is_nil/1) |> MapSet.new()

    events
    |> Enum.filter(&(&1["type"] == "topic.renamed" and undo_of(&1) == nil))
    |> Enum.reject(&MapSet.member?(undone, &1["seq"]))
    |> List.last()
  end

  @doc "Plan to revert the last rename: the current name goes back to the name before it. Errors: :nothing_to_undo, :name_changed."
  def rename_undo_plan(tid, current, events) do
    case rename_undo_target(events) do
      nil ->
        {:error, :nothing_to_undo}

      %{"seq" => seq, "payload" => %{"from" => from, "to" => to}} ->
        if to == current,
          do: {:ok, %{"op" => "rename_undo", "topic" => tid, "from" => current, "to" => from, "undo_of" => seq}},
          else: {:error, :name_changed}
    end
  end

  @live ~w(starting running working waiting_watch waiting_ask idle claimed errored)

  @doc """
  Dry run of merging topic `b` into topic `a`. `facts`: `:b_sessions` and `:b_watches` (rows), `:b_events` (count).
  Returns the plan with `"blockers"` (empty when the merge may run); nothing is read or written here.
  """
  def merge_plan(a, b, facts) do
    sessions = facts[:b_sessions] || []
    live = Enum.filter(sessions, &(&1["is_root"] not in [1, true] and &1["status"] in @live))

    blockers =
      for {true, why} <- [
            {a["id"] == b["id"], "same_topic"},
            {a["archived"] in [1, true], "target_archived"},
            {live != [], "live_sessions_in_source"}
          ],
          do: why

    %{
      "op" => "merge",
      "from" => b["id"],
      "into" => a["id"],
      "from_name" => b["name"],
      "into_name" => a["name"],
      "events" => facts[:b_events] || 0,
      "sessions" => length(sessions),
      "live_sessions" => Enum.map(live, & &1["name"]),
      "watches" => length(facts[:b_watches] || []),
      "blockers" => blockers
    }
  end

  @doc """
  Dry run of moving a topic's folder to `to`. `facts`: `:sessions` (rows), `:to_kind` (`:dir | :file | :missing`),
  `:same_device` (rename(2) works only within one filesystem), `:other_folders` (folders of the other topics: listed
  for the browser only, a topic may move into or under any of them, and topics may share a folder),
  `:worktrees` (names under `<from>/dev/worktrees`), `:roots` (project roots under the old folder),
  `:access` (`move_access/3` of the destination's parent: `:granted | :manager | :lili`). A destination outside the
  topic's write access is not a blocker: `"needs_access"` names the folder and who answers the access card.

  An existing folder is not moved onto: the plan becomes `"use_folder"`, the topic takes that folder as its own and
  nothing on disk moves (topics may share a folder), so open sessions do not block it; they keep their folder until
  they restart, and new sessions start in the new one.
  """
  def move_plan(row, to, facts) do
    from = row["folder"] || ""
    live = Enum.filter(facts[:sessions] || [], &(&1["status"] in @live))
    move? = facts[:to_kind] != :dir

    blockers =
      for {true, why} <- [
            {from == "", "no_folder"},
            {from == to, "same_folder"},
            {not String.starts_with?(to, "/"), "target_not_absolute"},
            {facts[:to_kind] == :file, "target_exists"},
            {move? and facts[:same_device] == false, "cross_filesystem"},
            {move? and inside?(to, from), "target_inside_source"},
            {move? and live != [], "live_sessions"}
          ],
          do: why

    Map.merge(carried(move?, to, facts), %{
      "topic" => row["id"],
      "from" => from,
      "to" => to,
      "live_sessions" => Enum.map(live, & &1["name"]),
      "blockers" => blockers
    })
  end

  # what a real move carries along; using an existing folder carries nothing and needs that folder itself
  defp carried(true, to, facts) do
    %{
      "op" => "move_folder",
      "worktrees" => facts[:worktrees] || [],
      "roots" => facts[:roots] || [],
      "needs_access" => needs_access(Path.dirname(to), facts[:access])
    }
  end

  defp carried(false, to, facts),
    do: %{"op" => "use_folder", "worktrees" => [], "roots" => [], "needs_access" => needs_access(to, facts[:access])}

  defp needs_access(dir, route) when route in [:manager, :lili], do: %{"dir" => dir, "route" => Atom.to_string(route)}
  defp needs_access(_dir, _route), do: nil

  @doc """
  Who lets a topic folder move into `dir`: `:granted` when `dir` lies inside the topic's approved project `roots`,
  `:manager` when it lies inside a write glob of Lili's topic grant (`grant_writes`), else `:lili`.
  """
  def move_access(dir, roots, grant_writes) do
    cond do
      Polianka.ProjectRoots.inside?(dir, roots) -> :granted
      Enum.any?(List.wrap(grant_writes), &grant_covers?(&1, dir)) -> :manager
      true -> :lili
    end
  end

  defp grant_covers?(g, dir) when is_binary(g) do
    case Polianka.ProjectRoots.glob_dir(g, nil) do
      base when is_binary(base) and base != "/" -> inside?(Path.expand(dir), base)
      _ -> false
    end
  end

  defp grant_covers?(_g, _dir), do: false

  @doc "True when `path` is `dir` or lies under it (whole path segments)."
  def inside?(path, dir) when is_binary(path) and is_binary(dir) and dir != "",
    do: path == dir or String.starts_with?(path, String.trim_trailing(dir, "/") <> "/")

  def inside?(_, _), do: false

  @doc "Short hash of a plan: first 16 hex chars of the sha256 of its deterministic term encoding."
  def plan_hash(plan) do
    :crypto.hash(:sha256, :erlang.term_to_binary(plan, [:deterministic]))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  defp undo_of(%{"payload" => %{"undo_of" => seq}}), do: seq
  defp undo_of(_), do: nil
end
