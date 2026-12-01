defmodule Polianka.Root.MgrCmd do
  @moduledoc """
  Manager batches through the command log (step 08). A flushed batch is one command `mgr:<batch_id>` (op `send`,
  class follow_up, target the manager session) in the topic's `Commands.Queue`, which sends it, retries transient
  errors and reports `{:cmd_result, nil, frame}` back to the Root.Server. The server keeps the batch in `inflight`
  only to know it is open: there is no private redelivery, and the batch ends with its command (ok, or dead). After a restart the open batches are handed to the
  queue again under the same id (the queue ignores an id it already holds), so the manager does not get one twice.
  """
  alias Polianka.Commands.Queue
  alias Polianka.Root.{Batch, MgrQueue}

  def cmd_id(batch_id), do: "mgr:" <> batch_id

  @doc "The batch id of a `:cmd_result` frame for a manager command, or nil."
  def batch_id(%{"id" => "mgr:" <> id}), do: id
  def batch_id(_), do: nil

  @doc """
  Queue batch `id`; `:ok`, or `:error` when there is no manager session or no queue supervisor runs.
  Options: `:attempt_ms` (default 5000) and `:reply_to`, the pid that gets the result (default the caller).
  """
  def submit(topic, sid, id, text, deliver, opts \\ []) do
    if is_binary(sid), do: queue(topic, sid, id, text, deliver, opts), else: :error
  end

  defp queue(topic, sid, id, text, deliver, opts) do
    attempt_ms = Keyword.get(opts, :attempt_ms, 5_000)
    reply_to = Keyword.get(opts, :reply_to) || self()
    args = %{"batch" => id}

    cmd = %{
      "id" => cmd_id(id),
      "op" => "send",
      "node" => sid,
      "class" => "follow_up",
      "args" => args,
      "idem_key" => cmd_id(id),
      "created_at" => DateTime.to_iso8601(DateTime.utc_now())
    }

    frame = %{"op" => "send", "node" => sid, "topic" => topic, "args" => args, "cmd_id" => cmd["id"]}
    send = {__MODULE__, :deliver_text, [deliver, sid, text]}

    if Queue.submit(topic, %{
         id: cmd["id"],
         cmd: cmd,
         frame: frame,
         send: send,
         reply_to: reply_to,
         attempt_ms: attempt_ms,
         keep: true
       }) == :ok, do: :ok, else: :error
  end

  @doc "The queue at load time from the saved state: batches the queue has not finished go back to the command queue under their id."
  def load_queue(opts, saved, group_wait_ms) do
    q =
      MgrQueue.new(
        group_wait_ms: Keyword.get(opts, :group_wait_ms, group_wait_ms),
        pending: saved["pending"] || [],
        inflight: saved["inflight"] || []
      )

    resume(q, opts, saved)
  end

  defp resume(q, opts, saved) do
    {sid, deliver} = {opts[:root_sid] || saved["root_sid"], opts[:deliver] || {Polianka.Root.Server, :no_deliver, []}}
    # a state saved before the command log owned the batch may hold "accepted" ones: the session has them, they end here
    {open, _accepted} = Enum.split_with(q.inflight, &(!&1["accepted"]))

    held =
      Enum.filter(
        open,
        &(submit(opts[:topic], sid, &1["id"], text(&1), deliver, attempt_ms: opts[:deliver_ms] || 5_000) == :ok)
      )

    # a batch the queue could not take goes back to pending, so it is sent again once
    q = MgrQueue.requeue(%{q | inflight: []}, open -- held)
    %{q | inflight: q.inflight ++ held}
  end

  @doc """
  Hand every open batch to the queue again under its id. The queue ignores an id it holds and answers one it has
  finished, so this is safe at any time and recovers a batch whose queue died (its result would never come).
  `reply_to` is the Root.Server pid when a task does the handing over (the default is the caller).
  """
  def resubmit_open(q, topic, sid, deliver, attempt_ms, reply_to \\ nil) do
    reply_to = reply_to || self()
    for b <- q.inflight, do: submit(topic, sid, b["id"], text(b), deliver, attempt_ms: attempt_ms, reply_to: reply_to)
    :ok
  end

  defp text(%{"text" => t}) when is_binary(t), do: t
  defp text(b), do: Batch.digest_text(b["items"]) <> "\n[mq_batch #{b["id"]}]"

  @doc "Keep the exact text sent for batch `id` in its in-flight row (notice lines included) for a resubmit after a restart."
  def remember_text(q, id, text),
    do: %{q | inflight: Enum.map(q.inflight, &if(&1["id"] == id, do: Map.put(&1, "text", text), else: &1))}

  @doc false
  def deliver_text(deliver, sid, text), do: answer(apply_cb(deliver, [sid, text, "follow_up"]))

  defp answer(:ok), do: {:ok, %{}}
  defp answer({:ok, _} = ok), do: ok
  defp answer({:error, _} = e), do: e
  defp answer(other), do: {:error, other}

  defp apply_cb({m, f, a}, args), do: apply(m, f, a ++ args)
  defp apply_cb(f, args) when is_function(f), do: apply(f, args)
  defp apply_cb(_, _), do: {:error, :no_deliver}

  @doc "A `:cmd_result` for a batch still open in `tasks`: `{ref, :ok | {:error, why}}`, else nil."
  def result(tasks, frame) do
    with id when is_binary(id) <- batch_id(frame),
         {ref, _} <- Enum.find(tasks, fn {_, {_, w}} -> w == {:batch, id} end) do
      {ref, if(frame["ok"], do: :ok, else: {:error, frame["error"]})}
    else
      _ -> nil
    end
  end

  @doc "Placeholders in `tasks` for the batches the queue holds after a restart, so their results are found."
  def open_tasks(q, tasks) do
    for b <- q.inflight, reduce: tasks, do: (acc -> Map.put(acc, make_ref(), {nil, {:batch, b["id"]}}))
  end
end
