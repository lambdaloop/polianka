defmodule Polianka.Tools.Hub.Send do
  @moduledoc """
  `hub_send` and `contact_parent`: input addressed to another session, model switches and
  resuming a stopped target.
  """

  alias Polianka.Boundary.ToolCall
  alias Polianka.Tools.Hub.{Lifecycle, Lookup, SessionReports}
  import Polianka.Tools.Hub.Common
  import Polianka.Tools.Hub.EdgeIo
  alias Polianka.Tools.Hub.DeliverRetry

  @levels ~w(off minimal low medium high xhigh)

  # hub_send / contact_parent: input.received addressed to another session, and the message
  # routed to the target's edge as an idempotent rpc command (key = the tool call), as TS root.ts
  @doc false
  def hub_send(a, ctx) do
    to = find_session(ctx, a.to)
    text = String.trim(to_string(a.text || ""))

    cond do
      to == nil -> {:error, "hub_send: unknown session #{a.to}"}
      to["id"] == ctx.session -> {:error, "hub_send: that is you"}
      true -> send_by_status(ctx, to, a, text)
    end
  end

  @doc false
  def contact_parent(a, ctx) do
    me = Lookup.get(ctx, "sessions", ctx.session)
    reason = if a.reason in ~w(blocked fyi done message), do: a.reason, else: "fyi"

    case me["parent"] do
      nil ->
        {:error, "contact_parent: this session has no parent"}

      parent ->
        name = me["name"] || ctx.session
        pname = node_name(ctx, parent)
        body = to_string(a.message || "")

        msg =
          if reason == "message",
            do: "[polianka] message from #{name} (reply with hub_send to \"#{name}\"):\n#{body}",
            else: "[polianka] report from #{name} (#{reason}):\n#{body}"

        # the topic manager gets reports through its wake queue (Root.Server.report: blocked or
        # next: manager wakes it, done/fyi wait as polianka.report cards for its next wake); a
        # sub-manager parent gets done/blocked as a follow_up, fyi stays a card on the hub
        routed =
          cond do
            reason == "message" -> deliver_or_retry(ctx, parent, "steer", msg)
            SessionReports.root_report(ctx, parent, me, reason, body, a.next) -> {:ok, :queued}
            reason == "fyi" -> {:ok, :recorded}
            true -> deliver_or_retry(ctx, parent, "follow_up", msg)
          end

        info = %{parent: parent, pname: pname, reason: reason, body: body, turn_kind: a.turn_kind}
        parent_routed(ctx, me, routed, info)
    end
  end

  defp send_by_status(ctx, to, a, text) do
    cond do
      to["status"] in ["stopped", "killed", "paused", "errored"] and a.lili_asked == true and root?(ctx) and text != "" ->
        lili_resume(ctx, to, text, a)

      to["status"] in ["stopped", "killed"] ->
        {:error,
         "hub_send: target_stopped: #{to["name"] || to["id"]} was stopped. If Lili asked to resume it, the manager sends with lili_asked: true."}

      to["status"] == "complete" ->
        send_to_complete(ctx, to, a, text)

      true ->
        send_or_switch(ctx, to, a, text)
    end
  end

  # Lili 11-24: a message to a ✔ session reopens it (session.reopened) and runs the message;
  # wake-only notices go through deliver/notify, never here, so they leave it complete
  defp send_to_complete(ctx, to, a, text) do
    if text != "" and not switch_requested?(a) do
      me = Lookup.get(ctx, "sessions", ctx.session)
      from = (me && (me["name"] || me["id"])) || ctx.session

      Lifecycle.session_op(
        "reopen",
        to,
        %{"text" => "[polianka] message from #{from} (reply with hub_send to \"#{from}\"):\n#{text}"},
        ctx,
        {"agent", "socket"}
      )
    else
      {:error, "hub_send: target_complete: #{to["name"]} is marked complete; send it text to reopen it."}
    end
  end

  defp send_or_switch(ctx, to, a, text) do
    cond do
      switch_requested?(a) and not descendant?(ctx, to["id"]) ->
        {:error, "hub_send: model/thinking can only be switched on your own descendants"}

      text == "" and not switch_requested?(a) ->
        {:error, "hub_send: text required"}

      match?({:error, _}, switch_rpc(a, to, ctx)) ->
        {:error, "hub_send: " <> elem(switch_rpc(a, to, ctx), 1)}

      text == "" ->
        hub_send_switch(ctx, to, a)

      true ->
        send_message(ctx, to, a, text)
    end
  end

  defp send_message(ctx, to, %ToolCall.HubSend{} = a, text) do
    me = Lookup.get(ctx, "sessions", ctx.session)
    from = (me && (me["name"] || me["id"])) || ctx.session
    anc = ancestor?(ctx, ctx.session, to["id"])
    # "[polianka]" marks it as a notice, not Lili's prompt: jcode's TUI shows one dim ◈ row and the hub folds it
    msg = "[polianka] message from #{from}#{if anc, do: "", else: " (reply with hub_send to \"#{from}\")"}:\n#{text}"
    # agent messages interleave with the target's steps (Lili 11-23): a steer goes in at its next
    # tool boundary, starts a turn when idle, and falls back to a follow-up if the turn ends first
    as = if a.as == "follow_up", do: "follow_up", else: "steer"
    # a model / thinking switch goes first: the message then runs on the new model
    sw = if switch_requested?(a), do: hub_send_switch_deliver(ctx, to, a), else: nil

    case deliver_or_retry(ctx, to["id"], as, msg) do
      {:ok, how} ->
        ok(
          [
            ev(ctx, 0, "input.received", %{
              "node" => to["id"],
              "from" => ctx.session,
              "actor" => "agent",
              "text" => text,
              "as" => as
            })
          ],
          if(sw, do: sw <> " ", else: "") <> delivered_note(to, how, as),
          %{"to" => to["id"], "delivered" => to_string(how)}
          |> then(&if(w = busy_note(to), do: Map.put(&1, "queued", w), else: &1))
        )

      {:error, e} ->
        {:error, "hub_send: #{e}"}
    end
  end

  # no host connected: the message is not delivered yet, so start the retry (30, 60, 120 s)
  defp deliver_or_retry(ctx, sid, as, msg) do
    case deliver(ctx, sid, as, msg) do
      {:ok, :queued_no_host} = queued ->
        DeliverRetry.start(ctx, sid, as, msg)
        queued

      other ->
        other
    end
  end

  defp delivered_note(to, :queued_no_host, _as) do
    name = to["name"] || to["id"]

    "Not delivered yet: #{name} has no host connected. The hub retries it at 30 s, 60 s and 120 s. Don't wait or poll; continue or end your turn."
  end

  defp delivered_note(to, how, as) do
    name = to["name"] || to["id"]

    case busy_note(to) do
      nil ->
        "Delivered to #{name}#{if how == :queued, do: " (queued; it gets it when its host reconnects)", else: ""}. Don't wait or poll; continue or end your turn."

      why when as == "steer" ->
        "Delivered to #{name} (#{why}): it sees your message at its next step. Don't wait or poll; continue or end your turn."

      why ->
        "queued: #{name} is busy (#{why}); it gets your message when that ends. Don't wait or poll; continue or end your turn."
    end
  end

  defp parent_routed(
         ctx,
         me,
         routed,
         %{parent: parent, pname: pname, reason: reason, body: body, turn_kind: turn_kind} = info
       ) do
    p = %{
      "node" => parent,
      "from" => ctx.session,
      "actor" => "agent",
      "text" => body,
      "reason" => reason,
      "turn_kind" => turn_kind
    }

    case routed do
      {:ok, :queued_no_host} ->
        queued_routed(ctx, me, p, info)

      {:ok, _} when reason == "message" ->
        ok(
          [ev(ctx, 0, "input.received", p, body)],
          "Sent to #{pname}; it will act on it and reply with hub_send if needed. Don't wait or poll; continue other work or end your turn.",
          %{"to" => parent, "reason" => reason, "routed_to" => pname}
        )

      {:ok, _} ->
        # a report (children.ts report): session.reported, on done report.json + report.snapshot, waiting siblings told
        evs = [ev(ctx, 0, "input.received", p, body) | SessionReports.report_events(ctx, me, reason, body, 1)]

        ok(evs, "Delivered to #{pname}. Do not wait or poll; continue other work or end your turn.", %{
          "to" => parent,
          "reason" => reason,
          "routed_to" => pname
        })

      {:error, e} ->
        {:error, "contact_parent: #{e}"}
    end
  end

  # no host yet: the report is still recorded (the manager sees it on its next wake); the delivery is retried
  defp queued_routed(ctx, me, p, %{parent: parent, pname: pname, reason: reason, body: body}) do
    extra = if reason == "message", do: [], else: SessionReports.report_events(ctx, me, reason, body, 1)

    ok(
      [ev(ctx, 0, "input.received", p, body) | extra],
      "Not delivered yet: #{pname} has no host connected. The hub retries it. Don't wait or poll; continue other work or end your turn.",
      %{"to" => parent, "reason" => reason, "routed_to" => pname, "delivered" => "queued_no_host"}
    )
  end

  # hub_send model / thinking (descendants only): the same rpc the web picker sends, delivered before the text.
  # The host applies it when jcode accepts it: at once when idle, at the end of a running turn when busy.
  defp switch_requested?(%ToolCall.HubSend{} = a), do: not blank?(a.model) or not blank?(a.thinking)

  # :none | {:ok, rpc} | {:error, why}
  defp switch_rpc(%ToolCall.HubSend{} = a, to, ctx) do
    m = a.model
    th = if blank?(a.thinking), do: nil, else: String.downcase(String.trim(to_string(a.thinking)))
    models = ctx[:models]

    cond do
      th != nil and th not in @levels ->
        {:error, Polianka.Tools.Models.unknown_thinking(th)}

      blank?(m) and th == nil ->
        :none

      blank?(m) ->
        {:ok, %{"type" => "set_thinking_level", "level" => th}}

      is_list(models) and models != [] ->
        switch_listed_model(m, th, to, ctx, models)

      true ->
        switch_plain_model(m, th)
    end
  end

  defp switch_listed_model(m, th, to, ctx, models) do
    prefer =
      case Lookup.get(ctx, "sessions", to["id"])["model"] do
        p when is_binary(p) -> p |> String.split("/") |> hd()
        _ -> nil
      end

    case Polianka.Tools.Models.resolve(m, models, prefer) do
      {:ok, r, mth} ->
        {:ok, put_if(%{"type" => "set_model", "provider" => r["provider"], "modelId" => r["id"]}, "level", th || mth)}

      {:error, _} ->
        {:error, Polianka.Tools.Models.unknown_model(m, models)}
    end
  end

  # no model list on this link: the host resolves it ("provider/id", "provider:id" or an id)
  defp switch_plain_model(m, th) do
    {base, mth} =
      case Regex.run(~r/^(.*):(#{Enum.join(@levels, "|")})$/, String.trim(to_string(m))) do
        [_, b, l] -> {b, l}
        _ -> {String.trim(to_string(m)), nil}
      end

    {:ok, put_if(%{"type" => "set_model", "model" => base}, "level", th || mth)}
  end

  defp hub_send_switch_deliver(ctx, to, %ToolCall.HubSend{} = a) do
    with {:ok, rpc} <- switch_rpc(a, to, ctx),
         host when host != nil <- msg_host(ctx, to["id"]) do
      cmd = %{
        "op" => "rpc",
        "session" => to["id"],
        "topic" => ctx.topic,
        "actor" => "agent",
        "from" => ctx[:session_id] || ctx[:session],
        "rpc" => rpc
      }

      what =
        [rpc["modelId"] || rpc["model"], rpc["level"] && "thinking #{rpc["level"]}"]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(", ")

      case command(host, "switch:" <> ctx.key, cmd) do
        {:ok, _} -> "Switch to #{what} sent to jcode: the row shows whether it applied, queued or refused it."
        other -> "Switch to #{what} NOT delivered: #{inspect(other)}."
      end
    else
      _ -> nil
    end
  end

  defp hub_send_switch(ctx, to, %ToolCall.HubSend{} = a) do
    note = hub_send_switch_deliver(ctx, to, a) || "No host for #{to["name"] || to["id"]}: the switch is recorded only."

    ok([], "#{note} (#{to["name"] || to["id"]}). Don't wait or poll; continue or end your turn.", %{
      "to" => to["id"],
      "switch" => true
    })
  end

  # Lili asked (the manager says so with lili_asked: true): relaunch a stopped session from its session
  # file (edge resume, like hub_session reopen) and queue the message behind the relaunch.
  @doc false
  # why a message to this session waits (its row's queued detail, a running turn or question), nil when it starts a turn
  def busy_note(%{"status_detail" => "queued: busy (" <> rest}), do: String.trim_trailing(rest, ")")
  def busy_note(%{"status" => "working"}), do: "working on a turn"
  def busy_note(%{"status" => "asking"}), do: "waiting for an answer"
  def busy_note(%{"status" => "starting"}), do: "starting"
  def busy_note(_), do: nil

  # lili_asked is the agent's own claim: it only counts in a turn Lili started or after she wrote
  # (frame "last_human"); a timer or watch wake-up cannot record the resume as her action
  defp lili_resume(ctx, to, text, a) do
    if lili_words(ctx, "") != "" or ctx[:actor] == "human" do
      resume_and_send(ctx, to, text, a)
    else
      {:error,
       "hub_send: lili_asked: no message from Lili in this turn; ask her, or send without lili_asked (a stopped session stays stopped)."}
    end
  end

  defp resume_and_send(ctx, to, text, %ToolCall.HubSend{} = a) do
    me = Lookup.get(ctx, "sessions", ctx.session)
    from = (me && (me["name"] || me["id"])) || ctx.session
    msg = "[polianka] message from #{from}:\n#{text}"
    as = if a.as == "follow_up", do: "follow_up", else: "steer"

    routed = resume_route(ctx, to, as, msg)

    case routed do
      {:ok, how} ->
        p = %{
          "actor" => "human",
          "via" => "manager",
          "prev_completed_at" => to["completed_at"],
          "prev_outcome" => to["outcome"],
          "with_message" => true,
          "relaunched" => true
        }

        ok(
          [
            on(ev(ctx, 0, "session.reopened", p, "↺ #{to["name"]} resumed"), to["id"]),
            ev(ctx, 1, "input.received", %{
              "node" => to["id"],
              "from" => ctx.session,
              "actor" => "agent",
              "text" => text,
              "as" => as
            })
          ],
          "Resumed #{to["name"] || to["id"]} (it was #{to["status"]}) and delivered your message#{if how == :queued, do: " (queued until its host reconnects)", else: ""}. Don't wait or poll; continue or end your turn.",
          %{"to" => to["id"], "resumed" => true, "delivered" => to_string(how)}
        )

      {:error, e} ->
        {:error, "hub_send: #{e}"}
    end
  end

  defp resume_route(ctx, to, as, msg) do
    with {:ok, _} <-
           resume_cmd(ctx, to["id"], "resume:#{ctx.key}:#{to["id"]}", %{
             "op" => "resume",
             "session" => to["id"],
             "topic" => ctx.topic,
             "reason" => "resumed (Lili asked)",
             "actor" => "human",
             "via" => "manager"
           }) do
      deliver(ctx, to["id"], as, msg)
    end
  end
end
