defmodule Polianka.Tools.Hub.ActionCards do
  @moduledoc """
  Manager checks for action cards routed to the topic's manager: an action the topic's approval mode leaves
  to it (`Polianka.ApprovalMode`, `manager_all` by default). The manager may approve one or decline it. Standing
  grants are Lili's to create, so the grant options are refused here.

  The code bounds are checked when the approval runs (`Polianka.Actions.Cards`): the action must still be
  declared in the topic's `.pi/hub.json` with the same declaration, available in the session's mode, and its
  arguments valid. A card of another topic, or one the topic's mode no longer leaves to the manager, is refused
  here.
  """

  alias Polianka.ApprovalMode

  @doc "`{:ok, chk}` when the manager may answer `opt` on the action card `ask` in the topic of `ctx`, else `{:error, why}`."
  def check(ask, opt, ctx) do
    topic = Map.get(ctx, :topic)

    cond do
      not Polianka.Projection.Inbox.manager_routed?(ask) ->
        {:error, nil}

      ask["status"] != "open" ->
        {:error, "that card is not open"}

      not is_binary(topic) or ask["topic"] != topic ->
        {:error, "that action card is not this topic's"}

      not ApprovalMode.manager_decides?(ApprovalMode.for_topic(topic), "action") ->
        {:error, "this topic's action cards are Lili's to decide"}

      opt in ~w(deny cancel reject) ->
        {:ok, %{kind: "action", bounds: "declining is always within bounds", class: "action", session: ask["session"]}}

      opt == "approve" ->
        {:ok,
         %{
           kind: "action",
           bounds: "declared in the topic's hub.json; its declaration, mode and arguments are checked on approve",
           class: "action",
           session: ask["session"]
         }}

      true ->
        {:error, "the manager may approve or decline an action card, not #{opt}: standing grants are Lili's"}
    end
  end
end
