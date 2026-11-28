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

  @doc "Short hash of a plan: first 16 hex chars of the sha256 of its deterministic term encoding."
  def plan_hash(plan) do
    :crypto.hash(:sha256, :erlang.term_to_binary(plan, [:deterministic]))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  defp undo_of(%{"payload" => %{"undo_of" => seq}}), do: seq
  defp undo_of(_), do: nil
end
