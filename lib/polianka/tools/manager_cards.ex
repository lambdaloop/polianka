defmodule Polianka.Tools.ManagerCards do
  @moduledoc """
  Approval-class cards routed to the topic's manager. An action card the manager may decide goes to it with its
  approve and decline options (its code bounds are checked when it is approved, see
  `Polianka.Tools.Hub.ActionCards`). A fix diff has no bound that lets the manager approve it, so it goes to the
  manager with its refusal reason and its decline option only, and Lili gets no card. Which classes the manager
  sees follows the topic's approval mode (Polianka.ApprovalMode).
  """

  alias Polianka.ApprovalMode
  alias Polianka.Boundary.Ledger

  @classes ~w(fix_diff action)
  @decline_ids ~w(reject deny cancel)
  # an action card the manager decides: approve it inside the code bounds, or decline it; grants stay Lili's
  @action_ids ["approve" | @decline_ids]

  @reasons %{"fix_diff" => "no bound lets the manager approve a fix diff"}

  @doc "Routes a fix diff or action card to the manager when the topic's approval mode lets it decide that class."
  def route(ask, ctx) do
    cls = ask["irreversible_class"]
    topic = ctx[:topic]

    if is_binary(topic) and cls in @classes and ApprovalMode.manager_decides?(ApprovalMode.for_topic(topic), cls),
      do: to_manager(ask, cls),
      else: ask
  end

  defp to_manager(ask, "action"), do: manager_action(ask)
  defp to_manager(ask, cls), do: decline_only(ask, Map.fetch!(@reasons, cls))

  @doc "Sends an action card to the manager with its approve and decline options and no refusal."
  def manager_action(ask) do
    options = Enum.filter(ask["options"] || [], &(&1["id"] in @action_ids))

    ask
    |> Map.put("route", "manager")
    |> Map.put("options", options)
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
