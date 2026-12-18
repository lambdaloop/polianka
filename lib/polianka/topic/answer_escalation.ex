defmodule Polianka.Topic.AnswerEscalation do
  @moduledoc """
  An answer that is still unconfirmed after it was driven again (`@after_redrives`) takes another route. The normal one
  is the topic's command queue to the edge, which can fail for minutes or hours (a missing process, `noproc`). The
  other is the session's own node: the text of the answer is steered into the asking session (a message when it is
  idle, a soft steer when it works), and the topic's manager is told. The command itself keeps going, so the receipt
  still comes when the normal route recovers. The event id is the command's, so a restart writes no second event.
  """
  require Logger

  alias Polianka.Topic.Write

  # redrives of one answer (a minute apart) before it escalates: about 1.5 min after the click
  @after_redrives 2

  @doc "Has this answer been driven again often enough to escalate (`redrives` counts the one just made)?"
  def due?(redrives), do: redrives == @after_redrives

  @doc "Tell the asking session the answer itself and the manager that it had to be routed around; one event."
  def escalate(st, cmd, waited_ms) do
    ask = get_in(cmd, ["args", "ask"])
    sid = cmd["node"]
    text = session_text(ask, cmd)

    if is_binary(sid), do: safely(fn -> steer(sid, text) end)
    if is_binary(sid), do: safely(fn -> tell_manager(st.topic, sid, manager_text(ask, sid, waited_ms)) end)
    Logger.error("topic #{st.topic}: answer #{cmd["id"]} to #{ask} unconfirmed after #{waited_ms} ms, escalated")

    ev =
      Write.build(
        st,
        %{
          id: "e_escalate_" <> cmd["id"],
          type: "ask.answer_escalated",
          node: sid,
          payload: %{"ask" => ask, "cmd" => cmd["id"], "waited_ms" => waited_ms, "status" => cmd["status"]}
        },
        "hub"
      )

    case Write.do_append(st, [ev]) do
      {:ok, _, st} ->
        st

      {:error, e, st} ->
        Logger.warning("topic #{st.topic}: answer escalation event not recorded: #{inspect(e)}")
        st
    end
  end

  @doc false
  def session_text(ask, cmd) do
    given = cmd |> Map.get("args", %{}) |> Map.drop(["ask", "ask_record"])

    "[polianka] Lili answered your question #{ask}, but the answer could not be delivered the normal way yet. " <>
      "Treat this as her answer: #{JSON.encode!(given)}. The card is closed."
  end

  defp manager_text(ask, sid, waited_ms) do
    "[polianka] The answer to ask #{ask} did not reach session #{sid} in #{div(waited_ms, 1000)} s; " <>
      "its text was steered in directly."
  end

  # the session's runtime takes a :steer note (steered into a running turn, a message when idle); found by its
  # registry key, like HostDeps.refusal, so the topic layer names no edge module
  defp steer(sid, text) do
    case Registry.lookup(Polianka.Registry, {:edge_rt_sid, sid}) do
      [{pid, _}] -> GenServer.cast(pid, {:host_note, sid, text, :steer})
      _ -> :ok
    end
  end

  defp tell_manager(topic, sid, text) do
    key =
      "answer-escalation:" <>
        sid <> ":" <> (:crypto.hash(:sha, text) |> Base.encode16(case: :lower) |> binary_part(0, 8))

    case Polianka.Locality.root_server(topic) do
      pid when is_pid(pid) -> GenServer.call(pid, {:line, key, text, true}, 5_000)
      _ -> :ok
    end
  end

  defp safely(fun) do
    fun.()
  rescue
    e -> Logger.warning("answer escalation notice failed: #{Exception.message(e)}")
  catch
    kind, why -> Logger.warning("answer escalation notice failed: #{kind} #{inspect(why, limit: 5)}")
  end
end
