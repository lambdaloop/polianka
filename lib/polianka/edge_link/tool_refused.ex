defmodule Polianka.EdgeLink.ToolRefused do
  @moduledoc """
  A durable tool call is answered by the core and then dropped from the edge store. A write that the core refused
  (ok false, no retry) and that nobody waits for was queued while the agent saw only "queued": the option
  `:tool_refused` (a fun of the call frame and the refusal text) tells the session why nothing was saved.
  """
  require Logger
  alias Polianka.EdgeStore

  @doc "Settle a tool_res: tell the session about an unattended refusal, then delete the durable row."
  def drop(opts, db, id, res, waits) do
    if waits == [] and res["ok"] == false, do: refused(opts[:tool_refused], db, id, res)
    EdgeStore.tool_del(db, id)
  end

  defp refused(fun, db, id, res) when is_function(fun, 2) do
    with %{} = frame <- EdgeStore.tool_get(db, id), do: fun.(frame, res["text"] || "refused")
    :ok
  rescue
    e -> Logger.warning("edge link: telling a session its #{id} call was refused failed: #{Exception.message(e)}")
  end

  defp refused(_, _, _, _), do: :ok
end
