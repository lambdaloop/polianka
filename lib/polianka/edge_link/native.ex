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

    * `turn_failed` -> kind `error` (role system: the failure, its class and any scheduled auto-resume)

  Everything else (message_accepted, turn_done, ...) yields no entry.

  `protocol_events/1` turns a turn end (`turn_done` / `turn_stopped` / `turn_failed`) into the
  protocol events the TS host emits at settle (root.ts settle): `turn.ended` (outcome, duration,
  tools_used, cost_delta_usd), `turn.error` for an errored turn, and a cost-only `session.status`
  when the turn carries cumulative cost. The edge attaches the turn summary (`Native.Turn.finish/3`)
  under payload `"turn"`; without it the turn state still reaches the hub, with null cost.

  `project/4` writes the entries and broadcasts live frames; `relay_delta/3` relays a coalesced
  live text delta on `"node:" <> sid` as `{:stream, sid, %{"ev" => "text_delta", "text" => t}}`.
  """
  alias Polianka.Topic.Transcript
  alias Polianka.EdgeLink.Native.Turn

  @doc "Transcript entry bodies for one link event (pure)."
  def entries(%{"type" => type} = ev) do
    p = if is_map(ev["payload"]), do: ev["payload"], else: %{}
    entries(type, p, ev["id"] || p["id"], ts(ev, p))
  end

  def entries(_), do: []

  defp entries("user", p, id, ts) when is_binary(id) do
    # provenance: only an actor of human/lili makes this Lili's bubble; "src" marks a native row so a
    # missing actor means "not proven human" rather than "legacy, guess from the text"
    e = entry("u:" <> id, "user", "user", ts, %{"text" => text(p["text"]), "src" => "native"})
        |> maybe("actor", p["actor"]) |> maybe("via", p["via"])
    [if(p["cmd_id"], do: Map.put(e, "cmd_id", p["cmd_id"]), else: e)]
  end

  defp entries("text_done", p, id, ts) when is_binary(id) do
    case text(p["text"]) do
      "" -> []
      t -> [entry("a:" <> id, "assistant_text", "assistant", ts, %{"text" => t} |> maybe("message_id", p["message_id"]) |> maybe("usage", is_map(p["usage"]) && p["usage"] || nil))]
    end
  end

  # jcode's tool_start carries only call_id and name today; if it ever carries `input`, the running
  # row shows its intent and a <= 2 KB args summary until tool_done fills in the full args
  defp entries("tool_start", %{"call_id" => c} = p, _id, ts) when is_binary(c) and c != "",
    do: [entry("tc:" <> c, "tool_call", "assistant", ts, %{"tool" => start_tool(p, c)})]

  # tool_exec: the assembled input is known, same row id as tool_start/tool_done; no input (old
  # daemon) -> no entry, so the running row is never downgraded
  defp entries("tool_exec", %{"call_id" => c, "input" => i} = p, _id, ts) when is_binary(c) and c != "" and i != nil,
    do: [entry("tc:" <> c, "tool_call", "assistant", ts, %{"tool" => start_tool(p, c)})]

  defp entries("tool_done", %{"call_id" => c} = p, _id, ts) when is_binary(c) and c != "" do
    call = %{"name" => p["name"], "call_id" => c} |> Map.merge(tool_args(p["name"], p["input"]))
    out = text(p["output"])
    out = if byte_size(out) > 8000, do: cap(out, 8000), else: out
    res = maybe(%{"name" => p["name"], "call_id" => c, "output" => out}, "error", p["error"]) |> maybe("diff", edit_diff(p))
    [
      entry("tc:" <> c, "tool_call", "assistant", ts, %{"tool" => call}),
      entry("tr:" <> c, "tool_result", "tool", ts, %{"text" => if(p["error"], do: text(p["error"]), else: out), "tool" => res})
    ]
  end

  # a failed turn is visible in the transcript (TS: the turn.error card); one row per turn end
  defp entries("turn_failed", p, id, ts) when is_binary(id) do
    t = if is_map(p["turn"]), do: p["turn"], else: %{}
    err = if Turn.generic?(t["error"]), do: Turn.reason_text(p, "turn_failed"), else: text(t["error"])
    info = classify_error(err)
    plan = if is_map(t["auto_resume"]), do: t["auto_resume"], else: %{}
    tail = if plan["in_s"], do: " · auto-retry in #{Polianka.Wake.AutoResume.in_text(plan["in_s"])}", else: ""
    [entry("err:" <> id, "error", "system", ts, %{"text" => "Turn failed (#{info.label}): #{err}#{tail}",
       "error" => %{"message" => err, "error_class" => info.cls, "retryable" => info.retryable, "auto_resume" => plan["in_s"] && plan}})]
  end

  # J16: the assistant's reasoning of one step (closed at its text / tool / turn end)
  defp entries("thinking", p, id, ts) when is_binary(id) do
    case text(p["text"]) do
      "" -> []
      t -> [entry("th:" <> id, "thinking", "assistant", ts, %{"text" => t})]
    end
  end

  # J13/J14: the transcript divider of a model / thinking switch
  defp entries("model_change", %{"silent" => true}, _id, _ts), do: []
  defp entries("model_change", p, id, ts) when is_binary(id),
    do: [entry("mc:" <> id, "model_change", "system", ts, %{"text" => text(p["text"])})]

  # J20: a context compaction row
  defp entries("compaction", p, id, ts) when is_binary(id),
    do: [entry("cp:" <> id, "compaction", nil, ts, %{"text" => text(p["text"] || "compacted")})]

  # J29: a root-injected custom message (entry c_<msg_id>, as TS jcode-map custom)
  defp entries("custom", %{"id" => mid} = p, _id, ts) when is_binary(mid),
    do: [entry("c_" <> mid, "custom", nil, ts, %{"text" => text(p["text"]), "custom_type" => p["custom_type"]} |> maybe("ref", p["ref"]))]

  defp entries(_, _, _, _), do: []

  # B88 (TS transcript.ts toolCallInfo/capArgs): write/edit args keep 256 kB, other tools 16 kB per
  # string and 50 array items; `args_cut` maps the dotted path of each cut value to its line / item count
  @arg_str_max 16 * 1024
  @write_str_max 256 * 1024
  @arg_array_max 50
  @doc false
  defp start_tool(p, c) do
    t = %{"name" => p["name"], "call_id" => c}

    case p["input"] do
      %{} = input ->
        t = maybe(t, "intent", is_binary(input["intent"]) && (if byte_size(input["intent"]) > 500, do: cap(input["intent"], 500), else: input["intent"]) || nil)
        json = JSON.encode!(input)
        if byte_size(json) <= 2048, do: Map.put(t, "args", input), else: Map.put(t, "args_summary", cap(json, 2048))

      s when is_binary(s) and s != "" ->
        Map.put(t, "args_summary", if(byte_size(s) > 2048, do: cap(s, 2048), else: s))

      _ ->
        t
    end
  end

  def tool_args(_name, nil), do: %{}
  def tool_args(name, args) do
    max = if name in ["write", "edit"], do: @write_str_max, else: @arg_str_max
    {v, cut} = cap_args(args, 0, max, %{}, "")
    if cut == %{}, do: %{"args" => v}, else: %{"args" => v, "args_cut" => cut}
  end

  defp cap_args(v, _d, max, cut, path) when is_binary(v) do
    if byte_size(v) <= max, do: {v, cut}, else: {cap(v, max), Map.put(cut, path, length(String.split(v, "\n")))}
  end
  defp cap_args(v, d, _max, cut, _path) when (is_map(v) or is_list(v)) and d > 6, do: {"…", cut}
  defp cap_args(v, d, max, cut, path) when is_list(v) do
    {out, cut} =
      v |> Enum.take(@arg_array_max) |> Enum.with_index()
      |> Enum.map_reduce(cut, fn {x, i}, c -> cap_args(x, d + 1, max, c, at(path, i)) end)
    if length(v) > @arg_array_max,
      do: {out ++ ["… #{length(v) - @arg_array_max} more"], Map.put(cut, path, length(v))},
      else: {out, cut}
  end
  defp cap_args(v, d, max, cut, path) when is_map(v) do
    {kv, cut} = Enum.map_reduce(v, cut, fn {k, x}, c -> {y, c} = cap_args(x, d + 1, max, c, at(path, k)); {{k, y}, c} end)
    {Map.new(kv), cut}
  end
  defp cap_args(v, _d, _max, cut, _path), do: {v, cut}

  defp at("", k), do: to_string(k)
  defp at(p, k), do: "#{p}.#{k}"

  defp cap(s, max) do
    valid_prefix(binary_part(s, 0, max)) <> "…"
  end

  defp valid_prefix(b) do
    if String.valid?(b) or b == "", do: b, else: valid_prefix(binary_part(b, 0, byte_size(b) - 1))
  end

  # an edit's context diff (pi: details.diff), capped like write args
  defp edit_diff(p) do
    d = p["diff"] || (is_map(p["details"]) && p["details"]["diff"]) || nil
    if is_binary(d) and d != "", do: (if byte_size(d) > @write_str_max, do: cap(d, @write_str_max), else: d)
  end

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

        for %{"type" => "compaction"} = ev <- list, do: refresh_after_compaction(topic, sid, ev, fn -> topic_projection(topic) end)

        case Enum.flat_map(list, &protocol_events/1) do
          [] -> :ok
          pes -> {:ok, _} = store.append(store_name, topic, enrich_reports(pes, topic, fn -> topic_projection(topic) end))
        end
      _ -> :ok
    end)
  end

  @doc """
  C33: a settle report (`session.reported`, not interim `waiting`) becomes the full report as
  contact_parent would make it (`Tools.session_report`: report.json, snapshot, siblings), keeping
  the settle extras. `proj_fun` returns the core projection or nil (then the bare event stays).
  """
  def enrich_reports(pes, topic, proj_fun) do
    Enum.flat_map(pes, fn
      %{"type" => "session.reported", "payload" => %{"reason" => r} = pl} = ev when r != "waiting" ->
        with proj when proj != nil <- proj_fun.(),
             {:ok, [_ | _] = evs} <- Polianka.Tools.Hub.session_report(proj, topic, pl["session"], r, pl["takeaway"], ev["ts"], ev["id"]) do
          Enum.map(evs, fn
            %{"type" => "session.reported"} = e -> %{e | "payload" => Map.merge(Map.take(pl, ~w(waiting_for stopped_by at)), e["payload"])}
            e -> e
          end)
        else
          _ -> [ev]
        end
      ev -> [ev]
    end)
  rescue
    _ -> pes
  end

  @doc "TS children.ts compaction_end: deliver the ledger refresh with the report outline."
  def refresh_after_compaction(topic, sid, ev, proj_fun) do
    with proj when proj != nil <- proj_fun.() do
      Polianka.Tools.Hub.ledger_refresh(proj, topic, sid, ev["id"] || get_in(ev, ["payload", "id"]) || "c")
    end
  rescue
    _ -> :ok
  end

  # the topic's own projection (the report builders read its sessions / ledger rows), nil when unavailable
  defp topic_projection(topic) do
    case Polianka.Topic.projection_state(topic) do
      {:ok, proj} -> proj
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  @doc "Relay a live (coalesced) text delta of session `sid` to its page."
  def relay_delta(sid, _topic, %{"type" => "text_delta", "payload" => %{"text" => t}}) when is_binary(sid) and is_binary(t),
    do: broadcast("node:" <> sid, {:stream, sid, %{"ev" => "text_delta", "text" => t}})

  # a live tool event (I11): the raw session event, same shape as a same-node `{:stream, sid, ev}`
  def relay_delta(sid, _topic, %{"type" => k, "payload" => %{} = p}) when is_binary(sid) and k in ~w(tool_start tool_exec tool_done),
    do: broadcast("node:" <> sid, {:stream, sid, Map.put(p, "ev", k)})

  def relay_delta(_, _, _), do: :ok

  @doc "Transcript page rows for a live tool event (an `ev` + `call_id` map), same ids as the durable entries."
  def live_entries(%{"ev" => k} = ev) when k in ~w(tool_start tool_exec tool_done) do
    p = Map.delete(ev, "ev")
    entries(k, p, nil, ts(%{}, p))
  end

  def live_entries(_), do: []

  @doc """
  Protocol events for one link event (pure): `turn.ended` (+ `turn.error`, + cost `session.status`)
  for a turn end of session `payload.sid`; `[]` for anything else. Ids derive from the link event id.
  """
  # a compaction's own end (Session.Server marks it) is not a turn
  def protocol_events(%{"payload" => %{"compaction" => true}}), do: []

  def protocol_events(%{"type" => type, "payload" => %{"sid" => sid} = p} = ev)
      when type in ~w(turn_done turn_stopped turn_failed) and is_binary(sid) do
    id = ev["id"] || p["id"]
    t = if is_map(p["turn"]), do: p["turn"], else: %{}
    error = if Turn.generic?(t["error"]), do: nil, else: t["error"]
    error = error || (type == "turn_failed" && Turn.reason_text(p, "turn_failed")) || nil
    outcome = t["outcome"] || outcome(type, error)
    error = if outcome == "errored", do: error || "turn errored with no reason recorded (#{type})", else: error
    at = ts(ev, p)

    payload =
      %{
        "outcome" => outcome,
        "last_text_excerpt" => truncate(t["last_text"] || "", 300),
        "duration_s" => t["duration_s"],
        "tools_used" => t["tools_used"] || [],
        "cost_delta_usd" => t["cost_delta_usd"],
        "nudged" => nil
      }
      |> maybe("tokens", t["tokens"])
      |> maybe("error", error)
      # C24/C26: who stopped it, a send-now interruption, harness retries, an agent-declared quiet turn
      |> maybe("stopped_by", t["stopped_by"])
      |> maybe("interrupted_by", t["interrupted_by"])
      |> maybe("retried", t["retried"])
      |> then(fn pl -> if t["quiet"] == true, do: Map.merge(pl, %{"quiet" => true, "turn_kind" => "housekeeping"}), else: pl end)

    info = if error, do: classify_error(error)
    payload = if error, do: Map.put(payload, "error_class", info.cls), else: payload
    # the auto-resume plan (`Root.Server.turn_ended/3`) under turn.auto_resume: while a resume is
    # scheduled the error stays hub-only until notify; without a plan it reaches Lili at once
    plan = if is_map(t["auto_resume"]), do: t["auto_resume"], else: nil
    payload = if plan && plan["in_s"], do: Map.put(payload, "auto_resume", %{"attempt" => (plan["attempts"] || 0) + 1, "in_s" => plan["in_s"], "max" => plan["max"]}), else: payload

    base = %{"node" => sid, "ts" => at}
    ended = Map.merge(base, %{"type" => "turn.ended", "id" => pid("turn.ended", id), "payload" => payload})

    errs =
      if outcome == "errored" and (plan == nil or plan["notify"] != false) do
        [Map.merge(base, %{"type" => "turn.error", "id" => pid("turn.error", id), "takeaway" => truncate("turn failed: #{error}", 120),
           "payload" => %{"error" => error, "retryable" => info.retryable, "error_class" => info.cls, "label" => info.label,
                          "auto_retrying" => (plan && plan["auto_retrying"]) == true, "attempts" => (plan && plan["attempts"]) || 0,
                          "since" => (plan && plan["since"]) || at, "retried" => (is_map(t["retried"]) && t["retried"]["count"]) || 0}})]
      else
        []
      end

    ctx = case t["context"] do
      %{"tokens" => tok} = c -> %{"context_tokens" => tok, "context_window" => c["context_window"]}
      _ -> %{}
    end
    cost =
      case t["cost"] do
        %{"cost_usd" => c} = cm when is_number(c) ->
          [Map.merge(base, %{"type" => "session.status", "id" => pid("session.status", id), "payload" => Map.merge(Map.take(cm, ~w(cost_usd cost_by_model tokens)), ctx)})]
        _ when ctx != %{} -> [Map.merge(base, %{"type" => "session.status", "id" => pid("session.status", id), "payload" => ctx})]
        _ -> []
      end

    [ended | errs] ++ settle_report(sid, id, at, outcome, t, p) ++ cost
  end

  # C40: a session whose launch failed for good: turn.error + an errored report (not for the root)
  def protocol_events(%{"type" => "launch_failed", "payload" => %{"sid" => sid} = p} = ev) when is_binary(sid) do
    id = ev["id"] || p["id"]
    at = ts(ev, p)
    err = "launch failed: #{text(p["reason"])}"
    info = classify_error(err)
    base = %{"node" => sid, "ts" => at}
    terr = Map.merge(base, %{"type" => "turn.error", "id" => pid("turn.error", id), "takeaway" => truncate(err, 120),
             "payload" => %{"error" => err, "retryable" => info.retryable, "error_class" => info.cls, "label" => info.label,
                            "auto_retrying" => false, "attempts" => 0, "since" => at, "retried" => 0}})
    rep = Map.merge(base, %{"type" => "session.reported", "id" => pid("session.reported", id),
            "payload" => %{"session" => sid, "reason" => "errored", "takeaway" => truncate(err, 400), "ask_ids" => [], "at" => at} |> maybe("name", p["name"])})
    if p["role"] in ["root", "manager"], do: [terr], else: [terr, rep]
  end

  # a working session's context usage (and running cost) between turn ends, throttled by Session.Server
  def protocol_events(%{"type" => "context", "payload" => %{"sid" => sid, "tokens" => tok} = p} = ev) when is_binary(sid) and is_number(tok) do
    pl = %{"context_tokens" => tok} |> maybe("context_window", p["context_window"])
    pl = case p["cost"] do
      %{"cost_usd" => c} = cm when is_number(c) -> Map.merge(pl, Map.take(cm, ~w(cost_usd cost_by_model tokens)))
      _ -> pl
    end
    [%{"node" => sid, "ts" => ts(ev, p), "type" => "session.status", "id" => pid("session.status", ev["id"] || p["id"]), "payload" => pl}]
  end

  # J9: pending inputs (steers awaiting injection + queued follow-ups)
  def protocol_events(%{"type" => "queue_update", "payload" => %{"sid" => sid} = p} = ev) when is_binary(sid) do
    n = length(List.wrap(p["steering"])) + length(List.wrap(p["follow_up"]))
    [%{"node" => sid, "ts" => ts(ev, p), "type" => "session.status", "id" => pid("session.status", ev["id"] || p["id"]),
       "payload" => %{"pending_inputs_count" => n}}]
  end

  # J13/J14/B44: an applied model / thinking switch (TS polianka_setting_applied) updates the session row;
  # "applied" re-sets the row to the level jcode runs when a repeated model_info changes nothing in the transcript
  # The effort jcode reports is a log (session.effort, origin jcode), never the session's stored thinking:
  # a jcode default (e.g. low for Opus 5.5) must not overwrite what the hub sent and replays on restart.
  def protocol_events(%{"type" => type, "payload" => %{"sid" => sid} = p} = ev) when type in ~w(model_change applied) and is_binary(sid) do
    pl = %{} |> maybe("model", p["model"])
    status = if pl == %{}, do: [], else: [%{"node" => sid, "ts" => ts(ev, p), "type" => "session.status", "id" => pid("session.status", ev["id"] || p["id"]), "payload" => pl}]
    effort = if is_binary(p["level"]),
      do: [%{"node" => sid, "ts" => ts(ev, p), "type" => "session.effort", "id" => pid("session.effort", ev["id"] || p["id"]),
             "payload" => %{"effort" => p["level"], "model" => p["model"], "origin" => "jcode", "outcome" => "reported"}}],
      else: []
    status ++ effort
  end

  # C37/C38: the session's run status (Session.Server emit_status via Tools.SessionStatus)
  def protocol_events(%{"type" => "status", "payload" => %{"sid" => sid, "status" => s} = p} = ev) when is_binary(sid) and is_binary(s) do
    [%{"node" => sid, "ts" => ts(ev, p), "type" => "session.status", "id" => pid("session.status", ev["id"] || p["id"]),
       "payload" => %{"status" => s, "status_detail" => p["status_detail"]} |> maybe("turn_start", p["turn_start"])}]
  end

  # C20: a relaunched daemon's bg tasks / swarm members are gone (subagent.reconcile live=[])
  def protocol_events(%{"type" => "subagent_reconcile", "payload" => %{"sid" => sid} = p} = ev) when is_binary(sid) do
    [%{"node" => sid, "ts" => ts(ev, p), "type" => "subagent.reconcile", "id" => pid("subagent.reconcile", ev["id"] || p["id"]),
       "payload" => %{"node" => sid, "live" => List.wrap(p["live"]), "at" => p["at"] || ts(ev, p), "reason" => p["reason"]}}]
  end

  # X7 (TS guardrt emitDecision, root holdOrReadOnly): a blocked tool-gate call
  def protocol_events(%{"type" => "guard_decision", "payload" => %{"sid" => sid} = p} = ev) when is_binary(sid) do
    tool = if is_binary(p["tool"]), do: p["tool"], else: ""
    reason = text(p["reason"] || "blocked")
    check = p["check"] || "policy"
    [%{"node" => sid, "ts" => ts(ev, p), "type" => "guard.decision", "id" => pid("guard.decision", ev["id"] || p["id"]),
       "takeaway" => truncate("blocked #{tool}: #{reason}", 200),
       "payload" => %{"node" => sid, "tool" => tool, "tool_call_id" => p["tool_call_id"], "check" => check, "class" => nil,
                     "targets" => [], "decision" => p["decision"] || "blocked", "ask" => nil, "cmd_excerpt" => p["cmd_excerpt"] || "",
                     "why" => %{"summary" => truncate(reason, 300), "by" => "rule", "rule" => check}}}]
  end

  def protocol_events(ev), do: injected_events(ev)

  # J2: the session injected Lili's message into its turn (the `user` row carrying her cmd_id): the
  # command is delivered whatever "queued"/"held" mark the edge wrote or has yet to write
  defp injected_events(%{"type" => "user", "payload" => %{"sid" => sid, "cmd_id" => cid} = p} = ev) when is_binary(sid) and is_binary(cid) do
    [%{"node" => sid, "ts" => ts(ev, p), "type" => "input.delivered", "id" => pid("input.delivered", "injected:" <> cid),
       "payload" => %{"node" => sid, "cmd_id" => cid, "how" => "injected", "at" => ts(ev, p)}}]
  end

  defp injected_events(_), do: []

  # C33 (TS children.onSettled): a turn that did not reach its parent itself (contact_parent) reports
  # at settle: interim `waiting` when a done turn waits on something (D65 waitingWhy, G8 quiet),
  # else the outcome; never after a send-now interruption
  defp settle_report(sid, id, at, outcome, t, p) do
    contacted = Enum.any?(t["tools_used"] || [], &(&1 in ["contact_parent", "session_report"]))
    why = if outcome == "done", do: (if t["quiet"] == true, do: "nothing (housekeeping)", else: Polianka.Root.Settle.waiting_why(settle_input(t)))
    reason = cond do
      not is_map(p["turn"]) -> nil
      # an auto-resume is scheduled: the session is not settled yet
      is_map(t["auto_resume"]) and t["auto_resume"]["in_s"] != nil -> nil
      contacted or t["interrupted_by"] != nil or t["role"] in ["root", "manager"] -> nil
      why != nil -> "waiting"
      outcome in ~w(done errored aborted) -> outcome
      true -> nil
    end
    if reason do
      tk = if outcome == "errored",
             do: (if Turn.generic?(t["error"]), do: nil, else: t["error"]) || Turn.reason_text(p, "turn end"),
             else: t["last_text"] || ""
      pl = %{"session" => sid, "reason" => reason, "takeaway" => truncate(to_string(tk), 400), "ask_ids" => [], "at" => at}
           |> maybe("waiting_for", why) |> maybe("name", t["name"]) |> maybe("stopped_by", t["stopped_by"])
      [%{"node" => sid, "ts" => at, "type" => "session.reported", "id" => pid("session.reported", id), "payload" => pl}]
    else
      []
    end
  end

  # D65 signals carried on turn.settle (Session.Server.settle_signals/2) + the final text
  defp settle_input(t) do
    sg = if is_map(t["settle"]), do: t["settle"], else: %{}
    %{"finalReport" => sg["final_report"] == true, "watches" => sg["watches"], "asks" => sg["asks"], "kids" => sg["kids"],
      "replies" => sg["replies"], "text" => t["last_text"]}
  end

  defp outcome("turn_stopped", _), do: "aborted"
  defp outcome("turn_failed", _), do: "errored"
  defp outcome(_, nil), do: "done"
  defp outcome(_, _), do: "errored"

  defp pid(_, nil), do: nil
  defp pid(kind, id), do: kind <> ":" <> id

  defp truncate(s, n) do
    s = text(s)
    if String.length(s) > n, do: String.slice(s, 0, n - 1) <> "…", else: s
  end

  # runtime/errors.ts RULES, in order
  @error_rules [
    {~r/context[_ ](length|window|overflow)|prompt is too long|too many tokens|maximum context|exceeds the (context|limit)|input is too long/i, "context", "context length", false},
    {~r/insufficient_quota|quota exceeded|out of budget|billing|usage limit (reached|exceeded)|monthly usage limit|available balance/i, "quota", "usage limit", false},
    {~r/\b429\b|rate[_ -]?limit|too many requests|resourceexhausted/i, "rate_limit", "rate limit", true},
    {~r/\b529\b|overloaded/i, "overloaded", "overloaded", true},
    {~r/\b40[13]\b|unauthori[sz]ed|authentication|invalid[_ ]api[_ ]key|oauth|forbidden|permission[_ ]denied/i, "auth", "authentication", false},
    {~r/\b(400|413|422)\b|invalid[_ ]request|bad request/i, "bad_request", "bad request", false},
    {~r/\b5\d\d\b|internal.?error|server.?error|bad gateway|service.?(is.?)?(temporarily.?)?unavailable|gateway timeout|provider returned (an )?error|upstream.?(request failed|connect)|unable to forward/i, "server", "server error", true},
    {~r/EAI_AGAIN|ECONNRESET|ECONNREFUSED|ENOTFOUND|ETIMEDOUT|EPIPE|socket hang up|connection.?(error|lost|refused)|other side closed|fetch failed|getaddrinfo|network|WebSocket|terminated|stream (was interrupted|ended|disconnected)|ended without|cut short/i, "network", "network", true},
    {~r/timed out|timeout/i, "timeout", "timeout", true}
  ]

  @doc "TS classifyError: `%{cls, label, retryable}` for an error message."
  def classify_error(e) do
    e = text(e)
    Enum.find_value(@error_rules, %{cls: "other", label: "error", retryable: false}, fn {re, cls, label, r} ->
      if Regex.match?(re, e), do: %{cls: cls, label: label, retryable: r}
    end)
  end

  defp broadcast(topic, msg) do
    if Process.whereis(Polianka.PubSub), do: Phoenix.PubSub.broadcast(Polianka.PubSub, topic, msg)
    :ok
  end
end

defmodule Polianka.EdgeLink.Native.Cost do
  @moduledoc """
  Running cost of one jcode session from its `token_usage` frames (port of TS host/jcode-cost.ts):
  list prices (jcode's pricing.rs) times a per-provider multiplier (anthropic 0.1). Counts identical
  to the previous frame are jcode's end-of-stream repeat (skipped); the same prompt with more output
  is the same call growing (only the difference counts); an unpriced model is counted as unpriced
  tokens, never as $0.
  """
  defstruct total: 0.0, by_model: %{}, unpriced: %{}, tokens: 0, last: nil

  @type t :: %__MODULE__{total: float(), by_model: map(), unpriced: map(), tokens: non_neg_integer(), last: term()}

  @anthropic %{
    "claude-opus-5-5" => {4, 20, 0.2}, "claude-fable-5-2" => {8, 40, 0.2}, "claude-fable-5-1" => {10, 50, 0.25},
    "claude-fable-5" => {10, 50, 1}, "claude-opus-5" => {5, 25, 0.5}, "claude-opus-4-8" => {5, 25, 0.5},
    "claude-opus-4-7" => {5, 25, 0.5}, "claude-opus-4-6" => {5, 25, 0.5}, "claude-opus-4-5" => {5, 25, 0.5},
    "claude-sonnet-5-5" => {2, 10, 0.1}, "claude-sonnet-5" => {2, 10, 0.2}, "claude-sonnet-4-6" => {3, 15, 0.3},
    "claude-sonnet-4-5" => {3, 15, 0.3}, "claude-sonnet-4-20250514" => {3, 15, 0.3}, "claude-haiku-5-5" => {0.1, 0.5, 0.01},
    "claude-haiku-4-5" => {1, 5, 0.1}
  }
  @openai %{
    "gpt-6.1-sol" => {2, 10, 0.1}, "gpt-6-astra" => {10, 50, 1}, "gpt-5.5" => {5, 30, 0.5}, "gpt-5.4" => {2.5, 15, 0.25},
    "gpt-5.4-mini" => {0.75, 4.5, 0.075}, "gpt-5.4-nano" => {0.2, 1.25, 0.02}, "gpt-5.3-codex" => {1.75, 14, 0.175},
    "gpt-5.2" => {1.75, 14, 0.175}, "gpt-5.2-codex" => {1.75, 14, 0.175}, "gpt-5.1" => {1.25, 10, 0.125},
    "gpt-5.1-codex" => {1.25, 10, 0.125}, "gpt-5" => {1.25, 10, 0.125}, "gpt-5-mini" => {0.25, 2, 0.025},
    "gpt-5-nano" => {0.05, 0.4, 0.005}
  }
  @multipliers %{"anthropic" => 0.1}

  def new, do: %__MODULE__{}

  @doc "List price `{input, output, cache_read}` USD per million tokens, or nil."
  def price(provider, model) do
    id = String.replace(to_string(model || ""), ~r/\[1m\]$/, "")
    cond do
      provider == "anthropic" or String.starts_with?(id, "claude-") -> @anthropic[id]
      provider == "openai" or String.starts_with?(id, "gpt-") -> @openai[id]
      true -> nil
    end
  end

  def multiplier(provider, cfg \\ nil) do
    case cfg && cfg[provider] do
      v when is_number(v) and v >= 0 -> v
      _ -> Map.get(@multipliers, provider, 1)
    end
  end

  @doc "USD cost of one call's tokens (multiplier applied), or nil when unpriced."
  def call_cost(provider, model, t, opts \\ []) do
    case price(provider, model) do
      nil -> nil
      {pi, po, pc} ->
        anthropic = provider == "anthropic" or String.starts_with?(to_string(model), "claude-")
        split = anthropic or t.cache_write > 0 or t.cache_read > t.input
        fresh = if split, do: t.input, else: max(0, t.input - t.cache_read - t.cache_write)
        write = if anthropic and opts[:cache_ttl_1h], do: 2, else: 1.25
        k = Keyword.get(opts, :multiplier, multiplier(provider)) / 1.0e6
        fresh * pi * k + t.output * po * k + t.cache_read * pc * k + t.cache_write * pi * write * k
    end
  end

  @doc "Account one `token_usage` frame priced as `provider/model`."
  def observe(%__MODULE__{} = c, f, provider, model, opts \\ []) do
    n = fn k -> case f[k] do v when is_number(v) -> v; _ -> 0 end end
    t = %{input: n.("input"), output: n.("output"), cache_read: n.("cache_read_input"), cache_write: n.("cache_creation_input")}
    provider = provider || provider_of(model)
    key = "#{provider}/#{model}"
    l = c.last
    same = l != nil and l.key == key and l.input == t.input and l.cache_read == t.cache_read and l.cache_write == t.cache_write and t.output >= l.output

    if same and t.output == l.output do
      c
    else
      usage = call_cost(provider, model, t, opts)
      all = t.input + t.output + t.cache_read + t.cache_write
      ntok = if same, do: t.output - l.output, else: all
      delta = if same and usage && l.usage, do: usage - l.usage, else: usage
      c = %{c | last: Map.merge(t, %{key: key, usage: usage}), tokens: c.tokens + ntok}
      if delta == nil,
        do: %{c | unpriced: Map.update(c.unpriced, key, ntok, &(&1 + ntok))},
        else: %{c | total: c.total + delta, by_model: Map.update(c.by_model, key, delta, &(&1 + delta))}
    end
  end

  defp provider_of(model) do
    m = to_string(model)
    cond do
      String.starts_with?(m, "claude-") -> "anthropic"
      String.starts_with?(m, "gpt-") -> "openai"
      true -> "unknown"
    end
  end

  @doc "session.status cost fields; `cost_usd` only when something was priced or nothing was spent (unknown is not $0)."
  def stats(%__MODULE__{} = c) do
    base = %{"cost_by_model" => Map.new(c.by_model, fn {k, v} -> {k, r6(v)} end), "tokens" => c.tokens}
    if c.total > 0 or c.unpriced == %{}, do: Map.put(base, "cost_usd", r6(c.total)), else: base
  end

  def r6(x), do: Float.round(x / 1, 6)
end

defmodule Polianka.EdgeLink.Native.Turn do
  @moduledoc """
  Per-session turn accumulator the edge keeps (pure). `observe/3` takes every jcode frame;
  `finish/3` at a turn end returns the summary to attach to the durable turn event as `"turn"`
  (read by `Polianka.EdgeLink.Native.protocol_events/1`) and resets for the next turn.
  Mirrors TS root.ts: tools_used (sorted names), duration_s, cost_delta_usd, last text, error.
  """
  alias Polianka.EdgeLink.Native.Cost
  defstruct active: false, started_ms: nil, tools: MapSet.new(), error: nil, last_text: nil,
            cost: %Cost{}, cost_at_start: 0.0, tokens_at_start: 0, model: nil, provider: nil, usage: nil

  @type t :: %__MODULE__{
          active: boolean(),
          started_ms: integer() | nil,
          tools: MapSet.t(),
          error: term(),
          last_text: String.t() | nil,
          cost: Cost.t(),
          cost_at_start: float(),
          tokens_at_start: non_neg_integer(),
          model: String.t() | nil,
          provider: String.t() | nil,
          usage: map() | nil
        }

  def new(opts \\ []), do: %__MODULE__{model: opts[:model], provider: opts[:provider]}

  def set_model(%__MODULE__{} = t, model, provider \\ nil), do: %{t | model: model, provider: provider}

  def observe(t, ev, now_ms \\ System.monotonic_time(:millisecond))

  def observe(%__MODULE__{} = t, %{"ev" => kind} = ev, now) do
    t = if not t.active and kind in ~w(user message_accepted tool_start text_delta token_usage session_status), do: start(t, now), else: t

    case kind do
      k when k in ~w(tool_start tool_done tool_call) ->
        if is_binary(ev["name"]), do: %{t | tools: MapSet.put(t.tools, ev["name"])}, else: t
      "token_usage" ->
        model = ev["model"] || t.model
        if model, do: add_usage(%{t | cost: Cost.observe(t.cost, ev, ev["provider"] || t.provider, model)}, t.cost), else: t
      # a refused request ("Already processing a message") is not the running turn's error
      # nor is the daemon refusing a late tool_result (a callback that outlived jcode's 120 s
      # timeout, e.g. across a hot-load): the agent already got the timeout as the tool's error
      "error" -> if t.active and not request_error?(ev), do: %{t | error: reason_text(ev, "error frame")}, else: t
      "text_done" -> if is_binary(ev["text"]) and ev["text"] != "", do: %{t | last_text: ev["text"]}, else: t
      _ -> t
    end
  end

  def observe(t, _, _), do: t

  # usage of the calls since the last text_done (tool-only steps roll into the next one), for the
  # assistant_text entry: input / cache_read / cache_write let the web show the cache hit rate (TS e44ad9d)
  defp add_usage(%__MODULE__{cost: %Cost{last: l} = c} = t, %Cost{last: l0} = c0) when l != l0 do
    same = l0 != nil and l0.key == l.key and l0.input == l.input and l0.cache_read == l.cache_read and l0.cache_write == l.cache_write
    d = if same, do: %{input: 0, cache_read: 0, cache_write: 0, output: l.output - l0.output},
          else: %{input: l.input, cache_read: l.cache_read, cache_write: l.cache_write, output: l.output}
    u = t.usage || %{"input" => 0, "cache_read" => 0, "cache_write" => 0, "output" => 0, "total_tokens" => 0, "cost_usd" => 0.0}
    u = %{u | "input" => u["input"] + d.input, "cache_read" => u["cache_read"] + d.cache_read, "cache_write" => u["cache_write"] + d.cache_write,
              "output" => u["output"] + d.output, "total_tokens" => u["total_tokens"] + d.input + d.cache_read + d.cache_write + d.output,
              "cost_usd" => u["cost_usd"] + (c.total - c0.total)}
    %{t | usage: u}
  end

  defp add_usage(t, _), do: t

  @doc "`{usage | nil, t}`: the usage gathered since the last call (put on the text_done that closes the step)."
  def take_usage(%__MODULE__{usage: nil} = t), do: {nil, t}
  def take_usage(%__MODULE__{usage: u} = t), do: {Map.update!(u, "cost_usd", &Cost.r6/1), %{t | usage: nil}}

  @doc """
  Context usage now (TS jcodeContextUsage): `%{"tokens", "context_window", "percent"}` from the last
  token_usage (input + cache read + cache write), nil before any usage.
  """
  def context(%__MODULE__{cost: %Cost{last: %{input: i, cache_read: r, cache_write: w}}} = t) when i + r + w > 0 do
    tok = i + r + w
    win = context_window(t.model)
    %{"tokens" => tok, "context_window" => win, "percent" => win && Float.round(tok / win * 100, 1)}
  end
  def context(_), do: nil

  @doc """
  Mid-turn context usage to publish, or nil (pure). `last` is `{tokens, level, at_ms}` of the last
  published reading (nil: none yet). Publishes the first reading, a crossing of the 80 / 95 % warning
  levels at once, else a change of >= 1000 tokens at most every 15 s. Returns `{context, last}`.
  """
  def context_due(t, last, now_ms) do
    case context(t) do
      nil -> nil
      %{"tokens" => tok, "percent" => pct} = c ->
        lvl = cond do
          is_number(pct) and pct >= 95 -> 2
          is_number(pct) and pct >= 80 -> 1
          true -> 0
        end
        due = case last do
          {ltok, llvl, at} -> lvl != llvl or (abs(tok - ltok) >= 1000 and now_ms - at >= 15_000)
          _ -> true
        end
        if due, do: {c, {tok, lvl, now_ms}}
    end
  end

  @doc "A model's context window (TS jcodeContextWindow); nil when unknown (a wrong denominator is worse than none)."
  def context_window(id) do
    m = id |> to_string() |> String.downcase() |> String.replace(~r{^[^/]*/}, "")
    cond do
      m == "" -> nil
      String.starts_with?(m, "claude") ->
        case Regex.run(~r/(opus|sonnet|haiku|fable)[-_ ]?(\d+)(?:[-_.](\d+))?/, m) do
          nil -> 200_000
          [_, fam, a | rest] ->
            b = case rest do [x] when byte_size(x) <= 2 -> String.to_integer(x); _ -> 0 end
            ver = String.to_integer(a) * 100 + b
            cond do
              fam == "haiku" and ver < 500 -> 200_000
              ver >= 407 -> 1_000_000
              ver == 406 -> if String.contains?(m, "[1m]"), do: 1_048_576, else: 200_000
              true -> 200_000
            end
        end
      Regex.match?(~r/^gpt-5\.3-codex-spark|^gpt-5(\.\d)?-chat/, m) -> 128_000
      Regex.match?(~r/^gpt-5\.([4-9]|\d\d)|^gpt-([6-9]|\d\d)/, m) -> 1_000_000
      String.starts_with?(m, "gpt-5") -> 272_000
      Regex.match?(~r/^gemini-(2\.0-flash|2\.5|3)/, m) -> 1_000_000
      Regex.match?(~r/glm-?(5[.p]?[23])/, m) -> 1_000_000
      String.contains?(m, "glm") -> 200_000
      true -> nil
    end
  end

  defp start(t, now),
    do: %{t | active: true, started_ms: now, tools: MapSet.new(), error: nil, cost_at_start: t.cost.total, tokens_at_start: t.cost.tokens}

  @request_errors ["Already processing a message", "Unknown or expired SDK tool call",
                   "SDK tool call belongs to another owner or session", "SDK tool call was cancelled"]
  @doc "An error frame that refuses one of our requests (a send or a tool_result), not the turn's own failure."
  def request_error?(%{"message" => m}) when is_binary(m), do: Enum.any?(@request_errors, &String.starts_with?(m, &1))
  def request_error?(_), do: false

  @generic ["", "error", "err", "failed", "turn failed", "unknown", "unknown error", "null", "nil"]

  @doc "True for a failure text that says nothing (\"error\", \"failed\", blank)."
  def generic?(nil), do: true
  def generic?(s), do: String.downcase(String.trim(to_string(s))) in @generic

  @doc """
  The real reason carried by a jcode frame (`error` / `turn_failed`): its message, reason or error
  text plus its code (`"rate limited (code 429)"`), never a bare "error". `what` names the frame
  for the fallback when the frame carries nothing but a generic word.
  """
  def reason_text(ev, what \\ "frame") do
    msg = Enum.find([ev["message"], ev["reason"], ev["error"], ev["detail"]], &(is_binary(&1) and not generic?(&1)))
    msg = msg || Enum.find_value([ev["error"], ev["reason"]], fn
      %{} = m -> m["message"] || m["reason"]
      _ -> nil
    end)
    code = ev["code"] && to_string(ev["code"])
    code = if code && not generic?(code), do: code
    cond do
      msg && code -> "#{msg} (code #{code})"
      msg -> to_string(msg)
      code -> "jcode #{what} #{code}"
      true -> "jcode #{what} without a message#{raw_hint(ev)}"
    end
  end

  defp raw_hint(ev) do
    r = Enum.find([ev["message"], ev["reason"], ev["error"]], &(&1 != nil))
    if r, do: " (#{inspect(r, limit: 5)})", else: ""
  end

  # a turn_failed frame: its own reason, else the error frame seen during the turn, else a fallback
  # that still says what happened
  defp failed_text(ev, seen) do
    own = reason_text(ev, "turn_failed")
    cond do
      not String.starts_with?(own, "jcode turn_failed without") -> own
      seen && not generic?(seen) -> seen
      true -> own
    end
  end

  @doc "`{summary, t}` for a turn end frame (`turn_done`, `turn_stopped`, `turn_failed`)."
  def finish(%__MODULE__{} = t, %{"ev" => kind} = ev, now \\ System.monotonic_time(:millisecond)) do
    error = if kind == "turn_failed", do: failed_text(ev, t.error), else: t.error
    outcome =
      case kind do
        "turn_stopped" -> "aborted"
        _ -> if error, do: "errored", else: "done"
      end

    s =
      %{
        "outcome" => outcome,
        "duration_s" => if(t.started_ms, do: Float.round((now - t.started_ms) / 1000, 1)),
        "tools_used" => t.tools |> MapSet.to_list() |> Enum.sort(),
        "cost_delta_usd" => Cost.r6(t.cost.total - t.cost_at_start),
        "tokens" => t.cost.tokens - t.tokens_at_start,
        "last_text" => t.last_text,
        "cost" => Cost.stats(t.cost),
        "model" => t.model
      }
      |> then(fn s -> case context(t) do nil -> s; c -> Map.put(s, "context", c) end end)
      |> then(fn s -> if error, do: Map.put(s, "error", error), else: s end)

    {s, %{t | active: false, started_ms: nil, tools: MapSet.new(), error: nil}}
  end
end
