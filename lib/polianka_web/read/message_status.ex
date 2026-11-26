defmodule PoliankaWeb.Read.MessageStatus do
  @moduledoc "Read of the projected bubble state (`message_status`), reached through `PoliankaWeb.Components.Data`."
  alias PoliankaWeb.Read

  @doc "Projected bubble state rows of a session, optionally only for command `ids`."
  @spec message_status(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def message_status(nid, opts \\ []) do
    t = Read.timeout(opts)
    q = if opts[:ids], do: %{"node" => nid, "ids" => opts[:ids]}, else: %{"node" => nid}

    with {:ok, tid} <- Read.topic_of(nid, t),
         {:ok, %{"message_status" => rows}} <-
           Read.safe_call(fn -> Polianka.Topic.call(tid, {:query, "message_status", q}, t) end) do
      {:ok, rows}
    end
  end
end
