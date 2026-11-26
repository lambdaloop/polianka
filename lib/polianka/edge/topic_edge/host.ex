defmodule Polianka.Edge.TopicEdge.Host do
  @moduledoc """
  What a topic edge does for its hosts (step 10): a watch wake, a root note and a custom message, delivered to a session.
  """
  alias Polianka.Edge.Runtime.{Answers, Notes, Roots}
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Ops

  defp wake_message(st, s, owner, text) do
    case s["notes"] do
      [_ | _] = notes ->
        msg = Notes.notes_prefix(notes) <> "\n\n" <> Polianka.Notice.compact(text)
        {msg, update(st, owner, %{"notes" => []})}

      _ ->
        {Polianka.Notice.compact(text), st}
    end
  end

  defp wake_send(m, root, owner, msg, text) do
    if is_pid(root), do: Answers.catch_exit(fn -> Polianka.Root.Server.record_wake(root, "watch", text) end)
    m.send_message(owner, msg)
  end

  @doc false
  def host_wake(st, owner, text) do
    if Roots.live?(st, owner) do
      m = mod(st)
      s = row(st, owner)
      # R6: a watch wake that starts a manager turn counts against the root's wake budget (logged, not blocked)
      root = if s["role"] in ["manager", "root"], do: st.roots[s["topic"]]
      # queued notes ride along with the wake (TS: handed over at the earliest moment)
      {msg, st} = wake_message(st, s, owner, text)
      run(st, fn -> wake_send(m, root, owner, msg, text) end)
      {:reply, :delivered, st}
    else
      {:reply, :pending_resume, st}
    end
  end

  @doc false
  def custom_send(m, sid, text, false), do: m.request(sid, %{req: "send_message", content: text, no_reply: true})

  def custom_send(m, sid, text, true) do
    if Roots.idle?(m, sid),
      do: m.send_message(sid, text),
      else: m.request(sid, %{req: "soft_interrupt", content: text, urgent: false})
  end

  @doc false
  def host_note(st, m, sid, text, wake?) do
    if Roots.live?(st, sid) do
      run(st, fn ->
        cond do
          wake? ->
            m.send_message(sid, Polianka.Notice.compact(text))

          not Roots.idle?(m, sid) ->
            m.request(sid, %{req: "soft_interrupt", content: Polianka.Notice.compact(text), urgent: false})

          true ->
            :ok
        end
      end)
    end

    {:noreply, st}
  end
end
