defmodule Polianka.Commands.Shadow do
  @moduledoc """
  Payloads of the `command.created` and `command.result` events: the command log is the one record of a
  command. `created` carries the whole command under "cmd", `result` its outcome under "result".
  """

  @result_keys ~w(status error detail data done_at timing)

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
  def fold(cmds, %{"type" => "command.created", "payload" => %{"cmd" => %{"id" => id} = c}}) do
    case cmds do
      # a retry re-records the same command with a higher attempt: it starts over, the old outcome is gone
      %{^id => old} -> if attempt(c) > attempt(old), do: Map.put(cmds, id, c), else: cmds
      _ -> Map.put(cmds, id, c)
    end
  end

  def fold(cmds, %{"type" => "command.result", "payload" => %{"cmd_id" => id, "result" => r}}) when is_map(r) do
    case cmds do
      %{^id => c} -> Map.put(cmds, id, Map.merge(c, r))
      _ -> cmds
    end
  end

  def fold(cmds, _), do: cmds

  @doc "Which try of the command this is: 1 for the first send, one more for every retry of the same id."
  def attempt(%{"attempt" => n}) when is_integer(n), do: n
  def attempt(_), do: 1

  def result(%{"status" => status} = done) do
    state = Map.get(%{"ok" => "done", "expired" => "expired", "dead" => "dead"}, status, "failed")

    %{
      "cmd_id" => done["id"],
      "state" => state,
      "reason" => done["error"],
      "node" => done["node"],
      "result" => Map.take(done, @result_keys)
    }
  end
end
