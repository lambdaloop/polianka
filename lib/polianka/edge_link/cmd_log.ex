defmodule Polianka.EdgeLink.CmdLog do
  @moduledoc """
  Commands core -> edge as events of the hidden topic `"_cmd:<edge>"`: `command.created` when core
  accepts a command, `command.result` when the edge answers (the edge appends it over `evs`, like every
  other event). Folding the topic gives the open commands, so nothing but the log is stored.
  """
  alias Polianka.EventStore

  def topic(edge), do: "_cmd:" <> edge

  @doc "The `command.created` event for a pending command record."
  def created(%{"edge" => edge, "id" => id} = rec),
    do: %{"id" => "cmd-" <> id, "type" => "command.created", "node" => edge, "payload" => rec}

  @doc "Append `command.created` for `rec`."
  def create(store, rec), do: EventStore.append(store, topic(rec["edge"]), [created(rec)])

  @doc "Fold the whole topic of `edge` into `%{id => record}` (status pending until a result event)."
  def load(store, edge), do: load(store, topic(edge), 0, %{})

  defp load(store, topic, after_seq, acc) do
    case EventStore.read(store, topic, after_seq, 1_000) do
      {:ok, []} ->
        {:ok, acc}

      {:ok, evs} ->
        acc = Enum.reduce(evs, acc, &fold(&2, &1))
        if length(evs) < 1_000, do: {:ok, acc}, else: load(store, topic, List.last(evs)["seq"], acc)

      e ->
        {:error, e}
    end
  end

  @doc "Apply one event of the command topic to the record map."
  def fold(acc, %{"type" => "command.created", "payload" => %{"id" => id} = rec}), do: Map.put_new(acc, id, rec)

  def fold(acc, %{"type" => "command.result", "payload" => %{"cmd_id" => id} = p}) do
    case acc do
      %{^id => %{"status" => "pending"} = c} -> Map.put(acc, id, done(c, p))
      _ -> acc
    end
  end

  def fold(acc, _), do: acc

  def done(c, p),
    do: Map.merge(c, %{"status" => p["status"], "result" => p["result"], "acked_at" => System.os_time(:millisecond)})

  @doc "Frame core -> edge carrying commands."
  def frame(recs), do: %{"t" => "cmds", "items" => for(c <- recs, do: Map.take(c, ["id", "cmd", "expires_at"]))}
end
