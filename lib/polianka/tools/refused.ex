defmodule Polianka.Tools.Refused do
  @moduledoc """
  A queued write (`hub_ask`, `hub_post`, ...) answers "queued" at once, so when core refuses it later
  (a validation error, an unknown topic) the agent would never learn that nothing was recorded. This
  tells the calling session: a steer into its running turn, a message if it is idle.
  """

  require Logger

  @doc "Tell the session of `frame` that its queued call was refused with `text`. Always `:ok`."
  def notify(%{"session_id" => sid, "tool" => tool}, text) when is_binary(sid) and is_binary(tool) do
    Polianka.Edge.Runtime.HostDeps.refusal(sid, message(tool, text))
  rescue
    e ->
      Logger.warning("tools: could not tell session #{sid} its #{tool} call was refused: #{Exception.message(e)}")
  end

  def notify(_frame, _text), do: :ok

  @doc false
  def message(tool, text) do
    "[polianka] #{tool} was not recorded: #{String.trim(to_string(text))}. Nothing was saved; " <>
      "fix the call and send it again."
  end
end
