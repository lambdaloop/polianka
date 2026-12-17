defmodule Polianka.Edge.TopicEdge.Host do
  @moduledoc """
  What a topic edge does for its hosts (step 10): a watch wake, a root note and a custom message, delivered to a session.
  """
  alias Polianka.Edge.Runtime.{Answers, Lease, Notes, Roots}
  alias Polianka.Harness.H
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Ops

  defp wake_message(st, s, owner, text) do
    case s["notes"] do
      [_ | _] = notes ->
        msg = Notes.notes_prefix(notes) <> "\n\n" <> Polianka.Notice.compact(text)
        {msg, update(st, owner, %{"notes" => []}), notes}

      _ ->
        {Polianka.Notice.compact(text), st, []}
    end
  end

  # the notes that rode along are cleared before this runs: when the send fails they are queued again
  defp wake_send(st, {m, root, owner}, msg, text, notes, mode) do
    if is_pid(root), do: Answers.catch_exit(fn -> Polianka.Root.Server.record_wake(root, "watch", text) end)
    res = Answers.catch_exit(fn -> wake_deliver(m, owner, msg, mode) end)
    if notes != [], do: Notes.requeue_unless_sent(st, owner, notes, res)
    res
  end

  # a steer reaches a busy session at once, as a host note does; an idle session or a follow-up gets a message
  defp wake_deliver(m, owner, msg, :steer) do
    if Roots.idle?(m, owner),
      do: m.send_message(owner, msg),
      else: m.request(owner, H.steer_text(msg, false))
  end

  defp wake_deliver(m, owner, msg, _mode), do: m.send_message(owner, msg)

  @doc false
  def host_wake(st, owner, text, mode) do
    if Roots.live?(st, owner) and Lease.attached?(st) do
      m = mod(st)
      s = row(st, owner)
      # R6: a watch wake that starts a manager turn counts against the root's wake budget (logged, not blocked)
      root = if s["role"] in ["manager", "root"], do: st.roots[s["topic"]]
      # queued notes ride along with the wake (TS: handed over at the earliest moment)
      {msg, st, notes} = wake_message(st, s, owner, text)
      run(st, fn -> wake_send(st, {m, root, owner}, msg, text, notes, mode) end)
      {:reply, :delivered, st}
    else
      {:reply, :pending_resume, st}
    end
  end

  @doc false
  def custom_send(m, sid, text, false), do: m.request(sid, H.send_quiet(text))

  def custom_send(m, sid, text, true) do
    if Roots.idle?(m, sid),
      do: m.send_message(sid, text),
      else: m.request(sid, H.steer_text(text, false))
  end

  @doc false
  def host_note(st, m, sid, text, wake?) do
    if Roots.live?(st, sid) and Lease.attached?(st) do
      run(st, fn ->
        cond do
          wake? == :steer ->
            custom_send(m, sid, Polianka.Notice.compact(text), true)

          wake? ->
            m.send_message(sid, Polianka.Notice.compact(text))

          not Roots.idle?(m, sid) ->
            m.request(sid, H.steer_text(Polianka.Notice.compact(text), false))

          true ->
            :ok
        end
      end)
    end

    {:noreply, st}
  end
end
