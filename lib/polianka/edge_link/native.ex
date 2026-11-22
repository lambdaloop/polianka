defmodule Polianka.EdgeLink.Native do
  @moduledoc """
  Transcript projection for sessions hosted by the Elixir edge (`Polianka.Session.Server`).

  The edge publishes jcode harness events over the link in EventStore shape
  (`%{"type", "id", "payload"}`, payload = the jcode event without `"ev"`). `entries/1` is pure:
  it turns one durable event into `transcript_entry` bodies in the shape `Polianka.Topic.Transcript`
  stores (`entry_id`, `kind`, `role`, `text`, `tool`, `ts`). Entry ids derive from the event id
  (or the tool call id), so replays and re-emits are idempotent.

    * `user` -> kind `user`
    * `text_done` -> kind `assistant_text` (full text; deltas are live only)
    * `tool_start` -> kind `tool_call` (name only; `tool_done` later fills in the input)
    * `tool_done` -> kind `tool_call` (name + input) and kind `tool_result` (output / error)

  Everything else (message_accepted, turn_done, ...) yields no entry.

  `project/4` writes the entries and broadcasts live frames; `relay_delta/3` relays a coalesced
  live text delta on `"node:" <> sid` as `{:stream, sid, %{"ev" => "text_delta", "text" => t}}`.
  """
  alias Polianka.Topic.Transcript

  @doc "Transcript entry bodies for one link event (pure)."
  def entries(%{"type" => type} = ev) do
    p = if is_map(ev["payload"]), do: ev["payload"], else: %{}
    entries(type, p, ev["id"] || p["id"], ts(ev, p))
  end

  def entries(_), do: []

  defp entries("user", p, id, ts) when is_binary(id) do
    e = entry("u:" <> id, "user", "user", ts, %{"text" => text(p["text"])})
    [if(p["cmd_id"], do: Map.put(e, "cmd_id", p["cmd_id"]), else: e)]
  end

  defp entries("text_done", p, id, ts) when is_binary(id) do
    case text(p["text"]) do
      "" -> []
      t -> [entry("a:" <> id, "assistant_text", "assistant", ts, maybe(%{"text" => t}, "message_id", p["message_id"]))]
    end
  end

  defp entries("tool_start", %{"call_id" => c} = p, _id, ts) when is_binary(c) and c != "",
    do: [entry("tc:" <> c, "tool_call", "assistant", ts, %{"tool" => %{"name" => p["name"], "call_id" => c}})]

  defp entries("tool_done", %{"call_id" => c} = p, _id, ts) when is_binary(c) and c != "" do
    call = maybe(%{"name" => p["name"], "call_id" => c}, "args", p["input"])
    out = text(p["output"])
    res = maybe(%{"name" => p["name"], "call_id" => c, "output" => out}, "error", p["error"])
    [
      entry("tc:" <> c, "tool_call", "assistant", ts, %{"tool" => call}),
      entry("tr:" <> c, "tool_result", "tool", ts, %{"text" => if(p["error"], do: text(p["error"]), else: out), "tool" => res})
    ]
  end

  defp entries(_, _, _, _), do: []

  defp entry(id, kind, role, ts, extra),
    do: Map.merge(%{"entry_id" => id, "kind" => kind, "role" => role, "ts" => ts}, extra)

  defp maybe(m, _k, nil), do: m
  defp maybe(m, k, v), do: Map.put(m, k, v)

  defp text(t) when is_binary(t), do: t
  defp text(nil), do: ""
  defp text(t), do: inspect(t)

  defp ts(ev, p) do
    case ev["ts"] || p["ts"] do
      t when is_binary(t) -> t
      _ -> DateTime.utc_now() |> DateTime.to_iso8601()
    end
  end

  @doc """
  Write the transcript entries of `evs` (one topic, link order) for their session and broadcast
  `{:ext_stream, topic, %{"node" => sid, "ev" => %{"type" => "message_end"}}}` on
  `"stream:" <> topic` per session that got entries. The session id is `payload.sid`.
  """
  def project(store, store_name, topic, evs) do
    evs
    |> Enum.group_by(fn ev -> is_map(ev["payload"]) && ev["payload"]["sid"] end)
    |> Enum.each(fn
      {sid, list} when is_binary(sid) ->
        case Enum.flat_map(list, &entries/1) do
          [] -> :ok
          es ->
            # a tool_call entry from tool_start and tool_done of one batch: keep the last
            es = es |> Enum.reverse() |> Enum.uniq_by(& &1["entry_id"]) |> Enum.reverse()
            :ok = Transcript.put(store, store_name, topic, sid, es, nil)
            broadcast("stream:" <> topic, {:ext_stream, topic, %{"node" => sid, "ev" => %{"type" => "message_end"}}})
        end
      _ -> :ok
    end)
  end

  @doc "Relay a live (coalesced) text delta of session `sid` to its page."
  def relay_delta(sid, _topic, %{"type" => "text_delta", "payload" => %{"text" => t}}) when is_binary(sid) and is_binary(t),
    do: broadcast("node:" <> sid, {:stream, sid, %{"ev" => "text_delta", "text" => t}})

  def relay_delta(_, _, _), do: :ok

  defp broadcast(topic, msg) do
    if Process.whereis(Polianka.PubSub), do: Phoenix.PubSub.broadcast(Polianka.PubSub, topic, msg)
    :ok
  end
end
