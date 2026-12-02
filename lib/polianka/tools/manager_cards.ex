defmodule Polianka.Tools.ManagerCards do
  @moduledoc """
  Approval-class cards the topic manager may only decline. A fix diff, an action card and a card
  Lili undid (a reopened build spec) have no bound that lets the manager approve them, so the card
  goes to the manager with its refusal reason and its decline option only, and Lili gets no card.
  Which classes the manager sees follows the topic's approval mode (Polianka.ApprovalMode).
  """

  alias Polianka.ApprovalMode
  alias Polianka.Boundary.Ledger

  @decline_ids ~w(reject deny cancel)

  @reasons %{
    "fix_diff" => "no bound lets the manager approve a fix diff",
    "action" => "no standing grant covers this action"
  }

  @doc "Routes a fix diff or action card to the manager when the topic's approval mode lets it decide that class."
  def route(ask, ctx) do
    cls = ask["irreversible_class"]
    topic = ctx[:topic]

    case Map.get(@reasons, cls) do
      why when is_binary(why) and is_binary(topic) ->
        if ApprovalMode.manager_decides?(ApprovalMode.for_topic(topic), cls),
          do: decline_only(ask, why),
          else: ask

      _ ->
        ask
    end
  end

  @doc "Sends a card to the manager with its refusal reason and only its decline option."
  def decline_only(ask, why) do
    reason =
      case Ledger.parse_why(why) do
        {:ok, text} -> text
        {:error, _} -> "outside the manager's bounds"
      end

    options = Enum.filter(ask["options"] || [], &(&1["id"] in @decline_ids))

    ask
    |> Map.put("route", "manager")
    |> Map.put("refusal", reason)
    |> Map.put("options", options)
    |> Map.update("body", reason, &(&1 <> "\n\nOutside your bounds: #{reason}. Decline it."))
  end
end
