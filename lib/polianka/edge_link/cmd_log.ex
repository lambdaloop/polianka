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
        # pruned per page: a long-lived edge has thousands of finished commands, and only the pending ones and the
        # recent finished ones (for an idem_key that comes again) are needed
        acc = evs |> Enum.reduce(acc, &fold(&2, &1)) |> prune()
        if length(evs) < 1_000, do: {:ok, acc}, else: load(store, topic, List.last(evs)["seq"], acc)

      e ->
        {:error, e}
    end
  end

  @doc "Apply one event of the command topic to the record map."
  def fold(acc, %{"type" => "command.created", "payload" => %{"id" => id} = rec}), do: Map.put_new(acc, id, rec)

  def fold(acc, %{"type" => "command.result", "payload" => %{"cmd_id" => id} = p} = ev) do
    case acc do
      %{^id => %{"status" => "pending"} = c} -> Map.put(acc, id, done(c, p, event_ms(ev)))
      _ -> acc
    end
  end

  def fold(acc, _), do: acc

  def done(c, p, at_ms \\ nil),
    do:
      Map.merge(c, %{
        "status" => p["status"],
        "result" => p["result"],
        "acked_at" => at_ms || System.os_time(:millisecond)
      })

  # when a result was recorded, from its event time (a replay must not make an old result look new)
  defp event_ms(%{"ts" => ts}) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp event_ms(_), do: nil

  @keep_done_ms 24 * 3_600_000

  @doc """
  Drop finished commands older than a day from a record map. Pending commands are never dropped. Non-durable
  commands expire after 24 h anyway, so an idem_key repeated after that is a new intent.
  """
  def prune(acc, now_ms \\ System.os_time(:millisecond)) do
    cutoff = now_ms - @keep_done_ms

    Map.reject(acc, fn
      {_, %{"status" => "pending"}} -> false
      {_, %{"acked_at" => at}} when is_integer(at) -> at < cutoff
      _ -> false
    end)
  end

  @doc "Frame core -> edge carrying commands."
  def frame(recs), do: %{"t" => "cmds", "items" => for(c <- recs, do: Map.take(c, ["id", "cmd", "expires_at"]))}
end
