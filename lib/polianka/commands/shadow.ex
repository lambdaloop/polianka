defmodule Polianka.Commands.Shadow do
  @moduledoc """
  Payloads of the `command.created` and `command.result` events: the command log is the one record of a
  command. `created` carries the whole command under "cmd", `result` its outcome under "result".
  """

  @result_keys ~w(status error detail data done_at)

  def created(c),
    do: %{
      "cmd_id" => c["id"],
      "op" => c["op"],
      "target" => c["node"],
      "actor" => c["actor"],
      "via" => c["via"],
      "cmd" => c
    }

  @doc "Fold one command event into a commands map (`id => command`); other events leave it as is."
  def fold(cmds, %{"type" => "command.created", "payload" => %{"cmd" => %{"id" => id} = c}}),
    do: Map.put_new(cmds, id, c)

  def fold(cmds, %{"type" => "command.result", "payload" => %{"cmd_id" => id, "result" => r}}) when is_map(r) do
    case cmds do
      %{^id => c} -> Map.put(cmds, id, Map.merge(c, r))
      _ -> cmds
    end
  end

  def fold(cmds, _), do: cmds

  def result(%{"status" => status} = done) do
    state = if status == "ok", do: "done", else: if(status == "expired", do: "expired", else: "failed")

    %{
      "cmd_id" => done["id"],
      "state" => state,
      "reason" => done["error"],
      "node" => done["node"],
      "result" => Map.take(done, @result_keys)
    }
  end
end
