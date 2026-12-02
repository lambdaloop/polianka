defmodule Polianka.Tools.ManagerCards do
  @moduledoc """
  Approval-class cards the topic manager may only decline, or for a tracked-code audit only revert.
  A fix diff, an action card and a card Lili undid (a reopened build spec) have no bound that lets
  the manager approve them, so the card goes to the manager with its refusal reason and its decline
  option only. A tracked-code audit keeps its revert option: keeping an unauthorized change stays
  Lili's. Lili gets no card for any of these. Which classes the manager sees follows the topic's
  approval mode (Polianka.ApprovalMode).
  """

  alias Polianka.ApprovalMode
  alias Polianka.Boundary.Ledger

  @decline_ids ~w(reject deny cancel)

  # class -> {why the manager may not approve it, the option ids it may still answer}
  @classes %{
    "fix_diff" => {"no bound lets the manager approve a fix diff", @decline_ids},
    "action" => {"no standing grant covers this action", @decline_ids},
    "tracked_code" => {"keeping an unauthorized change is Lili's: the manager may only revert it", ~w(revert)}
  }

  @doc "Routes a fix diff, action or tracked-code audit card to the manager when the topic's approval mode lets it decide that class."
  def route(ask, ctx) do
    cls = ask["irreversible_class"]
    topic = ctx[:topic]

    case Map.get(@classes, cls) do
      {why, ids} when is_binary(topic) ->
        if ApprovalMode.manager_decides?(ApprovalMode.for_topic(topic), cls),
          do: decline_only(ask, why, ids),
          else: ask

      _ ->
        ask
    end
  end

  @doc "Sends a card to the manager with its refusal reason and only the option ids it may answer."
  def decline_only(ask, why, ids \\ @decline_ids) do
    reason =
      case Ledger.parse_why(why) do
        {:ok, text} -> text
        {:error, _} -> "outside the manager's bounds"
      end

    options = Enum.filter(ask["options"] || [], &(&1["id"] in ids))

    ask
    |> Map.put("route", "manager")
    |> Map.put("refusal", reason)
    |> Map.put("options", options)
    |> Map.update("body", reason, &(&1 <> "\n\nOutside your bounds: #{reason}."))
  end
end
