defmodule Polianka.Root.MgrCmd do
  @moduledoc """
  Manager batches through the command log (flag `:command_log`, step 08). A flushed batch is one command
  `mgr:<batch_id>` (op `send`, class follow_up, target the manager session) in the topic's `Commands.Queue`, which
  sends it, retries transient errors and reports `{:cmd_result, nil, frame}` back to the Root.Server. The server
  keeps the batch in `inflight` only to know it is open: no private redelivery sweep. After a restart the open
  batches are handed to the queue again under the same id (the queue ignores an id it already holds), so the
  manager does not get one twice. With the flag off every function here says `:fallback` / does the old thing.
  """
  alias Polianka.Commands.Queue
  alias Polianka.Root.{Batch, MgrQueue}

  def enabled?(topic), do: Polianka.Flags.on?(topic, :command_log)

  def cmd_id(batch_id), do: "mgr:" <> batch_id

  @doc "The batch id of a `:cmd_result` frame for a manager command, or nil."
  def batch_id(%{"id" => "mgr:" <> id}), do: id
  def batch_id(_), do: nil

  @doc "Queue batch `id`; `:ok`, or `:fallback` when the flag is off or no queue supervisor runs."
  def submit(topic, sid, id, text, deliver) do
    if enabled?(topic) and is_binary(sid), do: queue(topic, sid, id, text, deliver), else: :fallback
  end

  defp queue(topic, sid, id, text, deliver) do
    args = %{"batch" => id}
    cmd = %{"id" => cmd_id(id), "op" => "send", "node" => sid, "class" => "follow_up", "args" => args, "idem_key" => cmd_id(id),
            "created_at" => DateTime.to_iso8601(DateTime.utc_now())}
    frame = %{"op" => "send", "node" => sid, "topic" => topic, "args" => args, "cmd_id" => cmd["id"]}
    send = fn -> answer(apply_cb(deliver, [sid, text, "follow_up"])) end
    if Queue.submit(topic, %{id: cmd["id"], cmd: cmd, frame: frame, send: send, reply_to: self()}) == :ok, do: :ok, else: :fallback
  end

  @doc "The queue at load time from the saved state: with the flag on, batches sent but not yet accepted go back to the command queue under their id."
  def load_queue(opts, saved, group_wait_ms) do
    q =
      MgrQueue.new(
        group_wait_ms: Keyword.get(opts, :group_wait_ms, group_wait_ms),
        redeliver_ms: opts[:redeliver_ms],
        pending: saved["pending"] || [],
        inflight: saved["inflight"] || []
      )

    if enabled?(opts[:topic]), do: resume(q, opts, saved), else: MgrQueue.start(q)
  end

  defp resume(q, opts, saved) do
    {sid, deliver} = {opts[:root_sid] || saved["root_sid"], opts[:deliver] || {Polianka.Root.Server, :no_deliver, []}}
    {open, accepted} = Enum.split_with(q.inflight, &(!&1["accepted"]))
    held = Enum.filter(open, &(submit(opts[:topic], sid, &1["id"], text(&1), deliver) == :ok))
    q = MgrQueue.start(%{q | inflight: accepted ++ (open -- held)})
    %{q | inflight: q.inflight ++ held}
  end

  defp text(b), do: Batch.digest_text(b["items"]) <> "\n[mq_batch #{b["id"]}]"

  defp answer(:ok), do: {:ok, %{}}
  defp answer({:ok, _} = ok), do: ok
  defp answer({:error, _} = e), do: e
  defp answer(other), do: {:error, other}

  defp apply_cb({m, f, a}, args), do: apply(m, f, a ++ args)
  defp apply_cb(f, args) when is_function(f), do: apply(f, args)
  defp apply_cb(_, _), do: {:error, :no_deliver}

  @doc "A `:cmd_result` for a batch still open in `tasks`: `{ref, :ok | {:error, why}}`, else nil."
  def result(tasks, frame) do
    with id when is_binary(id) <- batch_id(frame), {ref, _} <- Enum.find(tasks, fn {_, {_, w}} -> w == {:batch, id} end) do
      {ref, if(frame["ok"], do: :ok, else: {:error, frame["error"]})}
    else
      _ -> nil
    end
  end

  defp sending?(tasks, id), do: Enum.any?(tasks, fn {_, {_, w}} -> w == {:batch, id} end)

  @doc "Batches still being sent get `failed`: their send result requeues them held."
  def mark_failed(q, tasks) do
    inflight = Enum.map(q.inflight, &if(!&1["accepted"] and sending?(tasks, &1["id"]), do: Map.put(&1, "failed", true), else: &1))
    %{q | inflight: inflight}
  end

  def failed?(q, id), do: Enum.any?(q.inflight, &(&1["id"] == id and &1["failed"] == true))

  def accepted(q, id, seq) do
    %{q | inflight: Enum.map(q.inflight, &if(&1["id"] == id, do: Map.merge(&1, %{"accepted" => true, "acc" => seq}), else: &1))}
  end

  @doc "Accepted batches consumed by a turn before `seq` are done: `{done, q}`."
  def confirm_accepted(q, seq) do
    {done, keep} = Enum.split_with(q.inflight, &(&1["accepted"] && (&1["acc"] || 0) < seq))
    {done, %{q | inflight: keep}}
  end
end
