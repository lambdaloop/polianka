defmodule Polianka.Broker.ApprovalFailure do
  @moduledoc """
  Settles a request whose approval failed after its card was already answered (the grant write or the
  publish crashed). No card is left to close it, so it would stay "asked" and its Jobs row would read
  "waiting for approval" for good. It settles as "failed" (not run) instead: the row closes, waiters get
  the result, and a new request for the same command asks again.
  """

  alias Polianka.Broker

  @doc "Drops the failed approval `id` from `st.approving` and settles the ask as failed, if it is still asked."
  def settle(st, id, reason) do
    st = %{st | approving: Map.delete(st.approving, id)}

    case st.recs[id] do
      %{"state" => "asked"} = rec ->
        rec =
          Map.merge(rec, %{
            "state" => "failed",
            "result" => %{
              "exit" => nil,
              "output_tail" => "approval failed, not run: #{String.slice(inspect(reason), 0, 200)}",
              "ms" => nil
            }
          })

        st = Broker.put(st, rec)
        for _ <- 1..(rec["waiters"] || 1), do: st.deliver.(rec["session"], Broker.result(rec))
        st

      _ ->
        st
    end
  end
end
