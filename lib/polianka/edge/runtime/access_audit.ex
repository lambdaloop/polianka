defmodule Polianka.Edge.Runtime.AccessAudit do
  @moduledoc "Ends the life of an access intent: settles it and writes the audit row of a failure."
  alias Polianka.Access.Audit
  alias Polianka.Edge.Runtime.AccessIntents

  @doc "The intent of card `ask_id` was not applied to session `sid`: settle it failed and say why."
  def failed(sid, ask_id, reason) do
    reason = to_string(reason)

    if AccessIntents.state(ask_id) in ["pending", "delivered", nil] do
      AccessIntents.settle(ask_id, {:failed, reason})
      Audit.emit("access.failed", sid, "the answer to card #{ask_id} was not applied: #{reason}", %{"ask" => ask_id})
    end

    :ok
  end

  @doc "The intent of card `ask_id` was applied."
  def applied(ask_id), do: AccessIntents.settle(ask_id, :applied)
end
