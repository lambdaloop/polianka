defmodule PoliankaWeb.SessionLive.Commands do
  @moduledoc """
  Command events of the session page: answer an ask card, mark complete, topic-wide ops, the
  unsupervised-actions grant. Each returns the new socket.
  """
  use Phoenix.Component
  import Phoenix.LiveView
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.SessionLive.{Model, Pending}
  import PoliankaWeb.Components.Data, only: [g: 2]

  def event("complete", %{"node" => node}, socket) when is_binary(node) and node != "", do: complete(node, socket)
  def event("answer", %{"ask" => aid, "answer" => ans} = p, socket), do: answer(aid, String.trim(ans), p, socket)
  def event("answer", %{"ask" => aid, "answers" => %{} = raw} = p, socket), do: answers(aid, raw, p, socket)
  def event("topic_op", %{"op" => op}, socket), do: topic_op(op, socket)
  def event("unsup_grant", %{"when" => w}, socket) when w in ["24h", "7d", "topic"], do: unsup_grant(w, socket)

  # "✔ Mark complete…" on a done report card in the chat (ReportLive.Components.repline / repalert)
  defp complete(node, socket) do
    case Data.act(:complete, [node, []]) do
      {:error, r} -> Pending.err(socket, "Not marked complete (#{Model.fmt(r)}).")
      _ -> socket
    end
  end

  defp answer(_aid, "", _p, socket), do: Pending.err(socket, "Answer not sent (type an answer first).")

  defp answer(aid, ans, p, socket) do
    idem = "ask:" <> aid <> ":" <> Base.url_encode64(:crypto.hash(:sha256, ans), padding: false)
    send_answer(socket, aid, ans, idem, p)
  end

  # a several-question card: answers[qid][option | options[] | text]; blank questions are left out (skipped when the card allows)
  defp answers(aid, raw, p, socket) do
    answers = Model.clean_answers(raw)

    idem =
      "ask:" <>
        aid <>
        ":" <> Base.url_encode64(:crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(answers))), padding: false)

    send_answer(socket, aid, %{"answers" => answers}, idem, p)
  end

  defp send_answer(socket, aid, body, idem, p) do
    node = Model.present(p["node"]) || socket.assigns.nid

    opts =
      [idem_key: idem, node: node] ++
        List.wrap(if t = Model.present(p["topic"]) || Model.topic_id(socket.assigns.node), do: {:topic, t})

    case Data.act(:answer_ask, [aid, body, opts]) do
      {:ok, _} ->
        mark_ask(socket, aid, "answered")

      # a busy topic took longer than the page's cap: the answer runs on in its task (idempotent by idem_key), so it
      # is on its way, not refused; the timeline shows the real state once the hub records it
      {:error, r} when r in [:still_running, :timeout] ->
        mark_ask(socket, aid, "sending")

      {:error, r} ->
        Pending.err(socket, "Answer not sent (#{Model.fmt(r)}).")
    end
  end

  defp mark_ask(socket, aid, status) do
    assign(socket,
      asks: Enum.map(socket.assigns.asks, &if(to_string(g(&1, :id)) == aid, do: Map.put(&1, :status, status), else: &1))
    )
  end

  defp topic_op(op, socket) do
    a = Data.actions_mod()
    tid = Model.topic_id(socket.assigns.node)

    res =
      case op do
        "stop_all" -> a.stop_all(tid)
        "hold" -> a.hold(tid)
        _ -> {:error, "unknown topic operation"}
      end

    assign(socket, send_error: match?({:error, _}, res) && PoliankaWeb.Controls.Helpers.err_text(elem(res, 1)))
  end

  # Lili's own click (the page is behind her login): same human grant as Topic Settings, scope = any action
  defp unsup_grant(w, socket) do
    tid = Model.topic_id(socket.assigns.node)

    case Data.act(:allow_all_actions, [
           tid,
           w,
           [idem_key: "unsup-" <> Integer.to_string(System.unique_integer([:positive]))]
         ]) do
      {:error, r} -> Pending.err(socket, "Grant not created (#{Model.fmt(r)}).")
      _ -> socket |> assign(send_error: nil) |> put_flash(:info, "Manager may run actions without asking (#{w}).")
    end
  end
end
