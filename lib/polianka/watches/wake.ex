defmodule Polianka.Watches.Wake do
  @moduledoc """
  Pure parts of a watch wake (step 09): batch merge and cap, flush timing, the wake text, and the command that
  carries a flushed batch into the command log. A wake is delivered only through `Polianka.Commands.Queue`.
  """
  @max_batch 50
  @max_batch_age 5
  @attempt_ms 30_000
  alias Polianka.Commands.Held

  @doc "Merge `new` into a batch's items: unique by key, newest `@max_batch` kept."
  def merge(items, new, key), do: Enum.uniq_by(items ++ new, key) |> Enum.take(-@max_batch)

  def max_batch, do: @max_batch

  @doc "Is a batch that started at `first` too old to wait longer (`batch_ms * 5`)?"
  def old?(first, t, batch_ms), do: t - first >= batch_ms * @max_batch_age

  @doc "Delay in ms before the next flush: now when the batch is full."
  def flush_delay(items, batch_ms), do: if(length(items) >= @max_batch, do: 0, else: batch_ms)

  # results (done), status (near_limit, expired) and failures steer a running turn; other kinds wait for it to end
  @steer_kinds ~w(done near_limit expired failed stalled idle error broken unmatched)

  @doc "`{items sorted by kind, text, details, steer?}` of a flushed batch."
  def compose(items, order) do
    items = Enum.sort_by(items, &order.(&1.kind))
    steer = Enum.any?(items, &(&1.kind in @steer_kinds))
    details = %{"watches" => Enum.map(items, & &1.id), "kinds" => Enum.map(items, & &1.kind)}
    {items, Enum.map_join(items, "\n\n", & &1.text), details, steer}
  end

  @doc "Command id of a batch: `wake:<key>` (the idem_key), the same batch always maps to the same id."
  def command_id(items) do
    k = items |> Enum.map(&inspect(Map.get(&1, :wid) || {&1.id, &1.kind, &1[:at]})) |> Enum.sort() |> Enum.join(",")
    ("wake:" <> hash(k)) |> binary_part(0, 21)
  end

  defp hash(k), do: Base.encode16(:crypto.hash(:sha256, k), case: :lower)

  @doc "`{command, queue item}` for a flushed batch (`parts` is `{text, details, steer?}`)."
  def build(cfg, owner, items, {text, details, steer}, reply_to) do
    id = command_id(items)
    cmd = command(owner, text, Map.put(details, "cmd_id", id), steer, id)
    {cmd, item(cmd, cfg.wake, reply_to, Map.get(cfg, :wake_timeout_ms, @attempt_ms))}
  end

  @doc "The send command for an owner."
  def command(owner, text, details, steer, id) do
    %{
      "id" => id,
      "op" => "send",
      "target" => owner,
      "node" => owner,
      "class" => if(steer, do: "steer", else: "follow_up"),
      "args" => %{"text" => text, "watch_ids" => details["watches"], "details" => details},
      "idem_key" => id,
      "created_at" => DateTime.to_iso8601(DateTime.utc_now())
    }
  end

  @doc """
  The queue item: `send` runs the wake callback and maps its answer to the command log's result shape. An away
  owner (`:pending_resume`) is `{:error, :held}`: the queue parks the wake until `Queue.release/2`. Any other
  failure is a transient `errored` (a wake is `patient`: retried until its 24 h deadline). `merge` joins several
  parked follow-up wakes of one owner into one message.
  """
  def item(cmd, wake, reply_to, attempt_ms \\ @attempt_ms) do
    mode = if(cmd["class"] == "steer", do: :steer, else: :followUp)
    %{"text" => text, "details" => details} = cmd["args"]

    send = fn ->
      try do
        case wake.(cmd["target"], text, details, mode) do
          r when r in [:delivered, :queued, :ok] -> {:ok, %{"accepted" => true}}
          :pending_resume -> {:error, :held}
          other -> {:error, "errored: " <> inspect(other, limit: 5, printable_limit: 200)}
        end
      catch
        kind, why -> {:error, "errored: " <> String.slice(Exception.format(kind, why), 0, 200)}
      end
    end

    %{
      id: cmd["id"],
      cmd: cmd,
      frame: nil,
      send: send,
      reply_to: reply_to,
      patient: true,
      keep: true,
      attempt_ms: attempt_ms,
      merge: &merge_items(wake, &1, attempt_ms)
    }
  end

  @doc "One follow-up wake item for parked wake items of one owner (texts joined, members answered under their own ids)."
  def merge_items(wake, [first | _] = items, attempt_ms) do
    args = Enum.map(items, & &1.cmd["args"])
    members = Enum.flat_map(items, &Held.members/1)
    id = "wakes:" <> hash(members |> Enum.map(& &1.id) |> Enum.sort() |> Enum.join(","))
    pick = fn k -> Enum.flat_map(args, &(&1["details"][k] || [])) end

    details = %{
      "watches" => pick.("watches"),
      "kinds" => pick.("kinds"),
      "cmd_id" => id,
      "cmd_ids" => Enum.map(members, & &1.id)
    }

    steer = Enum.any?(items, &(&1.cmd["class"] == "steer"))
    cmd = command(first.cmd["target"], Enum.map_join(args, "\n\n", & &1["text"]), details, steer, id)
    Map.put(item(cmd, wake, first.reply_to, attempt_ms), :members, members)
  end
end
