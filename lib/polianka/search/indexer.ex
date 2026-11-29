defmodule Polianka.Search.Indexer do
  @moduledoc """
  Pure mapping from store events (and transcript entities) to search operations, a port
  of `polianka_hub/search/__init__.py` `index_event/2` and the transcript half of
  `index_pending/2`. Returns a list of ops for `Polianka.Search` to apply:

    * `{:put, doc}` upsert (doc: id, kind, topic, node, author, ts, title, body, status)
    * `{:status, doc_id, status}` change the status of an existing doc
    * `{:append, doc_id, text, status}` append to the body and set the status
  """

  @ansi ~r/\x1b\[[0-9;]*[A-Za-z]/
  @b64 ~r/[A-Za-z0-9+\/=]{200,}/

  @doc "Strip ANSI and long base64 runs, squeeze blanks, cap at ~16 KiB (head + tail)."
  def norm(nil), do: ""

  def norm(s) when is_binary(s) do
    s = s |> String.replace(@ansi, "") |> String.replace(@b64, "[base64 elided]") |> String.replace(~r/[ \t]+/, " ")

    s =
      if String.length(s) > 16_384,
        do: String.slice(s, 0, 12_288) <> "\n…\n" <> String.slice(s, -4096, 4096),
        else: s

    String.trim(s)
  end

  def norm(s), do: norm(to_string(s))

  defp put(id, kind, ev, node, author, title, body, status \\ nil) do
    {:put,
     %{
       id: id,
       kind: kind,
       topic: ev["topic"],
       node: node || ev["node"],
       author: author,
       ts: ev["ts"] || ev["received_at"] || "",
       title: String.slice(norm(title), 0, 300),
       body: norm(body),
       status: status
     }}
  end

  defp s(nil), do: ""
  defp s(v) when is_binary(v), do: v
  defp s(v) when is_map(v) or is_list(v), do: JSON.encode!(v)
  defp s(v), do: to_string(v)

  defp m(v) when is_map(v), do: v
  defp m(_), do: %{}
  defp l(v) when is_list(v), do: v
  defp l(_), do: []

  @doc "Ops for one event map (as from `EventStore.Reader.decode/1` or the events channel)."
  def event(%{"type" => t} = ev) do
    p = m(ev["payload"])
    do_event(t, p, ev)
  rescue
    _ -> []
  end

  def event(_), do: []

  defp do_event("post.created", p, ev), do: post_created(p, ev)
  defp do_event("result.created", p, ev), do: result_created(p, ev)
  defp do_event("result.reviewed", p, _ev), do: [{:status, "result:#{s(p["result"])}", p["status"]}]
  defp do_event("ask.created", p, ev), do: ask_created(p, ev)
  defp do_event("ask.answered", p, _ev), do: ask_answered(p)
  defp do_event("ledger.appended", %{"kind" => "status"} = p, _ev), do: ledger_status(p)
  defp do_event("ledger.appended", p, ev), do: ledger_entry(p, ev)
  defp do_event("watch.event", %{"kind" => k}, _ev) when k in ["progress", "wake"], do: []

  defp do_event("watch.event", p, ev),
    do: [put("watch:#{ev["id"]}", "watch", ev, nil, "system", ev["takeaway"] || p["watch"], p["digest"])]

  defp do_event(t, p, ev) when t in ["recovery.briefing", "session.handoff"],
    do: [put("briefing:#{ev["id"]}", "briefing", ev, nil, "agent", ev["takeaway"] || t, p["briefing_md"] || p["note"])]

  defp do_event("proposal.created", p, ev), do: proposal_created(p, ev)

  defp do_event("grant.changed", %{"op" => "created"} = p, ev),
    do: [
      put(
        "grant:#{s(p["policy"])}",
        "grant",
        ev,
        nil,
        "human",
        "#{s(p["policy"])} #{s(p["d12_class"])}",
        "#{s(p["scope"] || %{})} #{s(p["note"])}"
      )
    ]

  defp do_event("session.spawned", p, ev), do: session_spawned(p, ev)
  defp do_event(t, p, ev) when t in ["report.updated", "report.snapshot"], do: report_doc(p, ev)
  defp do_event(_, _, _), do: []

  defp post_created(p, ev) do
    caps = Enum.map_join(l(p["attachments"]), " ", fn a -> "#{s(a["caption"])} #{s(a["name"])}" end)
    [put("post:#{s(p["id"])}", "post", ev, p["node"], "agent", p["takeaway"], "#{s(p["text"])}\n#{caps}")]
  end

  defp result_created(p, ev) do
    res = m(p["result"])
    post = m(p["post"])
    prov = m(res["provenance"])
    params = Enum.map_join(m(prov["params"]), " ", fn {k, v} -> "#{k}=#{s(v)}" end)
    data = Enum.map_join(l(prov["data"]), " ", &s/1)

    [
      put(
        "result:#{s(res["id"])}",
        "result",
        ev,
        res["node"],
        "agent",
        res["claim"],
        "#{s(post["text"])}\n#{s(prov["cmd"])}\n#{data}\n#{params}",
        res["status"]
      )
    ]
  end

  defp ask_created(p, ev) do
    o = fn os -> Enum.map_join(l(os), " ", &option_text/1) end
    qs = Enum.map_join(l(p["questions"]), " ", fn q -> "#{s(q["question"])} #{o.(q["options"])}" end)

    [
      put(
        "ask:#{s(p["id"])}",
        "ask",
        ev,
        p["node"],
        "agent",
        p["takeaway"],
        "#{s(p["body"])}\n#{o.(p["options"])} #{qs}",
        "open"
      )
    ]
  end

  # an option is a {label, consequence} map or a plain string
  defp option_text(x) when is_map(x), do: "#{s(x["label"])} #{s(x["consequence"])}"
  defp option_text(x), do: s(x)

  defp ask_answered(p) do
    a = m(p["answer"])

    more =
      Enum.map_join(m(a["answers"]), " ", fn {k, v} ->
        v = m(v)
        "#{k}: #{s(v["option"]) || ""}#{Enum.join(l(v["options"]), " ")} #{s(v["text"])}"
      end)

    [{:append, "ask:#{s(p["ask"])}", "\nanswer: #{s(a["option"])} #{s(a["text"])} #{more}", "answered"}]
  end

  defp ledger_status(p) do
    st = m(p["status"])

    case %{"revert" => "reverted", "expire" => "expired", "reject" => "rejected", "confirm" => "active"}[st["op"]] do
      nil -> []
      status -> [{:status, "ledger:#{s(st["target"])}", status}]
    end
  end

  defp ledger_entry(p, ev) do
    e = m(p["entry"])

    if e["id"] in [nil, ""] do
      []
    else
      src = m(e["source"])
      author = if src["by"] == "human" or m(e["by"])["kind"] == "human", do: "human", else: "agent"
      tags = Enum.map_join(l(e["tags"]), " ", &s/1)

      doc =
        put(
          "ledger:#{e["id"]}",
          "ledger",
          ev,
          nil,
          author,
          String.slice(s(e["text"]), 0, 200),
          "#{s(e["text"])}\n#{s(e["body"])}\n#{tags}\n#{s(src["quote"])}",
          e["status"] || "active"
        )

      sup = if e["supersedes"], do: [{:status, "ledger:#{s(e["supersedes"])}", "superseded"}], else: []
      [doc | sup]
    end
  end

  defp proposal_created(p, ev) do
    b = m(p["body"])
    title = b["title"] || b["goal"] || b["name"] || ev["takeaway"]
    [put("proposal:#{s(p["proposal"])}", "proposal", ev, nil, "agent", title, String.slice(s(b), 0, 8000))]
  end

  defp session_spawned(p, ev) do
    se = m(p["session"])

    [
      put(
        "session:#{s(se["id"])}",
        "session",
        ev,
        se["id"],
        "system",
        "#{s(se["name"])} #{s(se["title"])}",
        p["task_card"] || se["title"]
      )
    ]
  end

  defp report_doc(p, ev) do
    doc = m(p["report"] || p["report_json"])
    sid = p["session"] || ev["node"]

    if sid in [nil, ""] or doc == %{} do
      []
    else
      blocks =
        Enum.map_join(l(doc["blocks"]), "\n", fn b ->
          b = m(b)
          Enum.map_join(["title", "text", "body", "caption", "md"], " ", &s(b[&1]))
        end)

      [
        put(
          "report:#{sid}",
          "report",
          ev,
          sid,
          "agent",
          doc["title"] || "Report",
          "#{s(doc["subtitle"])}\n#{s(doc["result"])}\n#{blocks}"
        )
      ]
    end
  end

  @doc "Ops for one transcript entity (kind `transcript_entry`, data as written by `Polianka.Import`)."
  def transcript(%{} = d) do
    e = if is_map(d["body"]), do: d["body"], else: %{}
    k = e["kind"] || d["kind"]
    kind = %{"user" => "msg_user", "assistant_text" => "msg_agent", "tool_call" => "tool", "tool_result" => "tool"}[k]

    if kind do
      tool = m(e["tool"])
      text = s(e["text"] || (is_binary(d["body"]) && d["body"]) || nil)

      {title, body} =
        if kind == "tool",
          do: {tool["name"], "#{s(tool["args_summary"])}\n#{text}"},
          else: {d["session_name"] || "", text}

      author = %{"msg_user" => "human", "msg_agent" => "agent", "tool" => "tool"}[kind]
      ev = %{"topic" => d["topic"], "node" => d["node"], "ts" => d["ts"] || ""}
      [put("msg:#{d["node"]}:#{d["entry_id"]}", kind, ev, d["node"], author, title, body)]
    else
      []
    end
  rescue
    _ -> []
  end

  def transcript(_), do: []
end
