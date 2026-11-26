defmodule Polianka.Edge.Runtime.Confirm do
  @moduledoc "Command ids for messages the runtime sends on its own (held, after-restart) and confirmation payloads (command log)."

  @doc "Send `text` through `deliver` with a fresh command id when the session module takes one; returns the id or nil."
  def send_text(m, sid, text, deliver) do
    if function_exported?(m, :send_message, 3) do
      cid = "wake:" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
      deliver.(fn -> m.send_message(sid, text, cmd_id: cid, actor: "agent") end)
      cid
    else
      deliver.(fn -> m.send_message(sid, text) end)
      nil
    end
  end

  @doc "The `waiting` part of an accepted-but-queued reply: why it waits and until when (the message deadline)."
  def waiting(reason) do
    until =
      DateTime.utc_now()
      |> DateTime.add(Polianka.Commands.Retry.deadline_ms("rpc"), :millisecond)
      |> DateTime.to_iso8601()

    %{"waiting" => %{"reason" => reason, "until" => until}}
  end

  @doc "input.delivered payload for an agent's command, or nil when there is nothing to confirm."
  def delivered(s, r, c, cid, how) do
    if s && is_binary(cid) && is_binary(r["message"]),
      do:
        %{"node" => s["id"], "cmd_id" => cid, "via" => c["via"], "how" => how || "sent"}
        |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  @doc "An answer that would create a standing grant (TS asks.ts:410)."
  def grant_answer?(a) do
    option = a["option"]
    gate = get_in(a, ["ask_record", "gate"]) || a["gate"]
    proposal? = is_map(gate) and gate["proposal"] not in [nil, false] and option != nil
    String.starts_with?(to_string(option || ""), "grant_") or proposal?
  end

  @doc "Live sessions of the topic (not the manager) whose name the text mentions."
  def named_children(sessions, topic, mgr_id, text, live) do
    for s <- sessions,
        s["topic"] == topic,
        s["id"] != mgr_id,
        s["status"] in live,
        is_binary(s["name"]),
        String.length(s["name"]) >= 4,
        Regex.match?(~r/(^|[^\w-])#{Regex.escape(s["name"])}($|[^\w-])/iu, text),
        do: s["id"]
  end
end
