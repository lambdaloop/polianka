defmodule Polianka.Access.Audit do
  @moduledoc """
  The `audit.auto` rows of the access path: an access change that failed, a grant that is bound in a launched
  sandbox, a write inside recorded access that the sandbox refused. Each row names the session, says why in one line
  and is what the access timeline (`Polianka.Access.Timeline`) shows. A failure also goes to the log and to the
  topic's manager.
  """
  alias Polianka.Edge.Runtime.HostDeps
  require Logger

  @actions ["access.failed", "access.bound", "access.erofs"]

  @doc "The audit actions of the access path."
  def actions, do: @actions

  @doc "The `audit.auto` payload of `action` for session `sid`; `summary` is the one-line reason."
  def payload(action, sid, summary, extra \\ %{}) when action in @actions do
    Map.merge(extra, %{
      "action" => action,
      "session" => sid,
      "why" => %{"summary" => summary, "by" => "rule", "rule" => action},
      "takeaway" => summary
    })
  end

  @doc """
  Publish the row off the caller (the manager line is a call into the topic's root). `access.failed` and
  `access.erofs` are also logged and sent to the manager.
  """
  def emit(action, sid, summary, extra \\ %{}) do
    if action != "access.bound", do: Logger.error("#{action} #{sid}: #{summary}")

    Polianka.Edge.Runtime.Ops.background(fn ->
      HostDeps.emit("audit.auto", sid, payload(action, sid, summary, extra), summary)
      if action != "access.bound", do: HostDeps.manager_line(sid, "[polianka] #{action} for #{sid}: #{summary}")
    end)

    :ok
  end
end
