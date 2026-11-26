defmodule Polianka.Watches.Wake do
  @moduledoc """
  Pure parts of a watch wake (step 09): batch merge and cap, flush timing, the wake text, and the command that
  carries a flushed batch into the command log (flag `:command_log`).
  """
  @max_batch 50
  @max_batch_age 5

  @doc "Merge `new` into a batch's items: unique by key, newest `@max_batch` kept."
  def merge(items, new, key), do: Enum.uniq_by(items ++ new, key) |> Enum.take(-@max_batch)

  def max_batch, do: @max_batch

  @doc "Is a batch that started at `first` too old to wait longer (`batch_ms * 5`)?"
  def old?(first, t, batch_ms), do: t - first >= batch_ms * @max_batch_age

  @doc "Delay in ms before the next flush: now when the batch is full."
  def flush_delay(items, batch_ms), do: if(length(items) >= @max_batch, do: 0, else: batch_ms)

  @doc "`{items sorted by kind, text, details, steer?}` of a flushed batch."
  def compose(items, order) do
    items = Enum.sort_by(items, &order.(&1.kind))
    steer = Enum.any?(items, &(&1.kind in ["failed", "stalled", "idle", "error"]))
    details = %{"watches" => Enum.map(items, & &1.id), "kinds" => Enum.map(items, & &1.kind)}
    {items, Enum.map_join(items, "\n\n", & &1.text), details, steer}
  end

  @doc "Command id of a batch: `wake:<key>` (the idem key), the same batch always maps to the same id."
  def command_id(items) do
    k = items |> Enum.map(&inspect(Map.get(&1, :wid) || {&1.id, &1.kind, &1[:at]})) |> Enum.sort() |> Enum.join(",")
    "wake:" <> Base.encode16(:crypto.hash(:sha256, k), case: :lower) |> binary_part(0, 21)
  end

  @doc "`{command, queue item}` for a flushed batch (`parts` is `{text, details, steer?}`)."
  def build(cfg, owner, items, {text, details, steer}, reply_to) do
    cmd = command(owner, text, details, steer, command_id(items))
    {cmd, item(cmd, cfg.wake, reply_to)}
  end

  @doc "The task body of a direct wake: runs the callback with a timeout and reports `{:wake_done, wid, res}` to the hub."
  def runner(%{wake: wake, owner: owner, text: text, details: details, steer: steer, tmo: tmo, hub: hub, wid: wid}) do
    fn ->
      # trap exits so a crashing wake (linked task) becomes a result we can report, never a silent loss
      Process.flag(:trap_exit, true)
      t = Task.async(fn -> wake.(owner, text, details, if(steer, do: :steer, else: :followUp)) end)

      res =
        case Task.yield(t, tmo) || Task.shutdown(t, :brutal_kill) do
          {:ok, r} -> r
          {:exit, why} -> {:error, why}
          nil -> {:error, :timeout}
        end

      send(hub, {:wake_done, wid, res})
    end
  end

  @doc "The send command for an owner."
  def command(owner, text, details, steer, id) do
    %{"id" => id, "op" => "send", "target" => owner, "node" => owner, "class" => if(steer, do: "steer", else: "follow_up"),
      "args" => %{"text" => text, "watch_ids" => details["watches"], "details" => details}, "idem_key" => id,
      "created_at" => DateTime.to_iso8601(DateTime.utc_now())}
  end

  @doc "The queue item: `send` runs the wake callback and maps its answer to the command log's result shape."
  def item(cmd, wake, reply_to) do
    mode = if(cmd["class"] == "steer", do: :steer, else: :followUp)
    %{"text" => text, "details" => details} = cmd["args"]

    send = fn ->
      case wake.(cmd["target"], text, details, mode) do
        r when r in [:delivered, :queued, :ok] -> {:ok, %{"accepted" => true}}
        :pending_resume -> {:error, "busy: owner not live"}
        other -> {:error, other}
      end
    end

    %{id: cmd["id"], cmd: cmd, frame: nil, send: send, reply_to: reply_to}
  end
end
