defmodule Polianka.Session.Submit do
  @moduledoc """
  `Session.Server.submit/2`: hand one command for a session to the command queue instead of calling the
  session. `Commands.Queue` keeps the session's commands in order, retries a transient error (session briefly
  gone, slow or errored) with backoff until the deadline, and calls `:on_fail` when it gave up.

  `cmd` is `%{"op" => "send_message" | "steer", "text" => text}` plus optional `"cmd_id"`, `"actor"`, `"via"`,
  `"images"`, `"reminder"`, `"after_turn"`, `"attachments"` (the options `Session.Server.send_message/3` takes). Returns `:ok`,
  `:no_supervisor` when the queue is not running (the caller then calls the session itself) or
  `{:error, :bad_command}`.
  """
  alias Polianka.Edge.Delivery
  alias Polianka.Session.Server

  @ops ~w(send_message steer)
  @opts [
    {"cmd_id", :cmd_id},
    {"actor", :actor},
    {"via", :via},
    {"images", :images},
    {"reminder", :reminder},
    {"after_turn", :after_turn},
    {"attachments", :attachments}
  ]

  def submit(sid, cmd, opts \\ [])

  def submit(sid, %{"op" => op, "text" => text} = cmd, opts) when is_binary(sid) and op in @ops and is_binary(text) do
    Delivery.deliver(sid, fn -> apply_cmd(sid, op, text, send_opts(cmd)) end, opts)
  end

  def submit(_sid, _cmd, _opts), do: {:error, :bad_command}

  defp apply_cmd(sid, "send_message", text, o), do: Server.send_message(sid, text, o)
  defp apply_cmd(sid, "steer", text, o), do: Server.steer(sid, text, o)

  defp send_opts(cmd), do: for({k, key} <- @opts, cmd[k] not in [nil, false], do: {key, cmd[k]})
end
