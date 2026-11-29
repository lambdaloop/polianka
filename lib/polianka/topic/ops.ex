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
  `:same_device` (rename(2) works only within one filesystem), `:other_folders` (folders of the other topics),
  `:worktrees` (names under `<from>/dev/worktrees`), `:roots` (project roots under the old folder).
  """
  def move_plan(row, to, facts) do
    from = row["folder"] || ""
    live = Enum.filter(facts[:sessions] || [], &(&1["status"] in @live))
    others = facts[:other_folders] || []

    blockers =
      for {true, why} <- [
            {from == "", "no_folder"},
            {from == to, "same_folder"},
            {not String.starts_with?(to, "/"), "target_not_absolute"},
            {facts[:to_kind] != :missing, "target_exists"},
            {facts[:same_device] == false, "cross_filesystem"},
            {Enum.any?(others, &inside?(to, &1)), "target_inside_other_topic"},
            {inside?(to, from), "target_inside_source"},
            {live != [], "live_sessions"}
          ],
          do: why

    %{
      "op" => "move_folder",
      "topic" => row["id"],
      "from" => from,
      "to" => to,
      "live_sessions" => Enum.map(live, & &1["name"]),
      "worktrees" => facts[:worktrees] || [],
      "roots" => facts[:roots] || [],
      "blockers" => blockers
    }
  end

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
