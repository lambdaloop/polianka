defmodule Polianka.Commands.Shadow do
  @moduledoc "Payloads of the shadow-written `command.created` and `command.result` events."

  def created(c), do: %{"cmd_id" => c["id"], "op" => c["op"], "target" => c["node"], "actor" => c["actor"], "via" => c["via"]}

  def result(%{"status" => status} = done) do
    state = if status == "ok", do: "done", else: if(status == "expired", do: "expired", else: "failed")
    %{"cmd_id" => done["id"], "state" => state, "reason" => done["error"], "node" => done["node"]}
  end
end
